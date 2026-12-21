require "spec"
require "http/client"
require "compress/gzip"
require "file_utils"
require "../src/saci"

RANGE_SPEC_ROOT = File.join(Dir.tempdir, "saci-range-spec-#{Random::Secure.hex(4)}")
RANGE_SPEC_BODY = String.build { |io| 1000.times { |i| io << (i % 10) } }
RANGE_SPEC_JSON = %({"type":"FeatureCollection","features":[#{(["{\"type\":\"Feature\"}"] * 100).join(",")}]})
Dir.mkdir_p(File.join(RANGE_SPEC_ROOT, "tiles"))
File.write(File.join(RANGE_SPEC_ROOT, "data.bin"), RANGE_SPEC_BODY)
File.write(File.join(RANGE_SPEC_ROOT, "empty.bin"), "")
File.write(File.join(RANGE_SPEC_ROOT, "city.geojson"), RANGE_SPEC_JSON)
File.write(File.join(RANGE_SPEC_ROOT, "tiles", "city.pmtiles"), RANGE_SPEC_BODY)

class RangeFilesController < Saci::Controller
  def show
    send_file File.join(RANGE_SPEC_ROOT, "tiles", "city.pmtiles"), disposition: "inline"
  end

  def geojson
    send_file File.join(RANGE_SPEC_ROOT, "city.geojson"), disposition: "inline"
  end

  def tagged
    response.headers["ETag"] = %("v1")
    send_file File.join(RANGE_SPEC_ROOT, "data.bin"), content_type: "application/x-custom"
  end

  def cached
    path = File.join(RANGE_SPEC_ROOT, "data.bin")
    info = File.info(path)
    return unless stale?(etag: Saci::HTTPRange.file_etag(info), last_modified: info.modification_time, strong: true)
    send_file path
  end

  def inline_bare
    send_file File.join(RANGE_SPEC_ROOT, "tiles", "city.pmtiles"), disposition: "inline", filename: false
  end

  def no_disposition
    send_file File.join(RANGE_SPEC_ROOT, "data.bin"), disposition: nil
  end

  def data_inline
    send_data "hello", disposition: "inline", filename: false, content_type: "text/plain"
  end
end

def range_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/files/show", RangeFilesController, :show
    r.get "/files/tagged", RangeFilesController, :tagged
    r.get "/files/cached", RangeFilesController, :cached
    r.get "/files/geojson", RangeFilesController, :geojson
    r.get "/files/inline-bare", RangeFilesController, :inline_bare
    r.get "/files/no-disposition", RangeFilesController, :no_disposition
    r.get "/files/data-inline", RangeFilesController, :data_inline
  end
end

def range_config(compression : Bool = false) : Saci::Configuration
  config = Saci::Configuration.new
  config.public_file_server.enabled = true
  config.public_file_server.root = RANGE_SPEC_ROOT
  config.public_file_server.cache_control = "public, max-age=60"
  config.compression.enabled = compression
  config.compression.min_size = 32
  config
end

def range_headers(range : String, **extra) : HTTP::Headers
  headers = HTTP::Headers{"Range" => range, "Accept-Encoding" => "identity"}
  extra.each { |key, value| headers[key.to_s.gsub('_', '-')] = value }
  headers
end

describe Saci::HTTPRange do
  it "parses the three single-range forms" do
    Saci::HTTPRange.parse("bytes=0-99", 1000).should eq([Saci::HTTPRange::Span.new(0, 99)])
    Saci::HTTPRange.parse("bytes=900-", 1000).should eq([Saci::HTTPRange::Span.new(900, 999)])
    Saci::HTTPRange.parse("bytes=-100", 1000).should eq([Saci::HTTPRange::Span.new(900, 999)])
    Saci::HTTPRange.parse("bytes=-5000", 1000).should eq([Saci::HTTPRange::Span.new(0, 999)])
    Saci::HTTPRange.parse("bytes=990-5000", 1000).should eq([Saci::HTTPRange::Span.new(990, 999)])
    Saci::HTTPRange.parse("Bytes = 1-2", 1000).should eq([Saci::HTTPRange::Span.new(1, 2)])
  end

  it "reports unsatisfiable ranges as empty and ignores malformed headers" do
    Saci::HTTPRange.parse("bytes=1000-", 1000).should eq([] of Saci::HTTPRange::Span)
    Saci::HTTPRange.parse("bytes=-0", 1000).should eq([] of Saci::HTTPRange::Span)
    Saci::HTTPRange.parse("bytes=0-", 0).should eq([] of Saci::HTTPRange::Span)
    Saci::HTTPRange.parse("bytes=5-1", 1000).should be_nil
    Saci::HTTPRange.parse("bytes=a-b", 1000).should be_nil
    Saci::HTTPRange.parse("bytes=+1-2", 1000).should be_nil
    Saci::HTTPRange.parse("items=0-1", 1000).should be_nil
    Saci::HTTPRange.parse("bytes=", 1000).should be_nil
    Saci::HTTPRange.parse("bytes=0-1,2-3", 1000).not_nil!.size.should eq(2)
  end

  it "checks If-Range with a strong ETag comparison or an exact date" do
    modified = Time.utc(2026, 1, 2, 3, 4, 5)
    request = ->(value : String) { HTTP::Request.new("GET", "/", HTTP::Headers{"If-Range" => value}) }
    Saci::HTTPRange.if_range_matches?(HTTP::Request.new("GET", "/"), nil, nil).should be_true
    Saci::HTTPRange.if_range_matches?(request.call(%("abc")), %("abc"), nil).should be_true
    Saci::HTTPRange.if_range_matches?(request.call(%("abc")), %("xyz"), nil).should be_false
    Saci::HTTPRange.if_range_matches?(request.call(%(W/"abc")), %(W/"abc"), nil).should be_false
    Saci::HTTPRange.if_range_matches?(request.call(%("abc")), %(W/"abc"), nil).should be_false
    Saci::HTTPRange.if_range_matches?(request.call(HTTP.format_time(modified)), nil, modified).should be_true
    Saci::HTTPRange.if_range_matches?(request.call(HTTP.format_time(modified + 1.second)), nil, modified).should be_false
    Saci::HTTPRange.if_range_matches?(request.call("not a date"), nil, modified).should be_false
  end
end

describe "Saci::Middleware::Static byte ranges" do
  it "advertises ranges and sends a strong ETag on full responses" do
    Saci::TestSession.serve(range_router, config: range_config) do |app|
      response = app.get("/data.bin")
      response.status_code.should eq(200)
      response.headers["Accept-Ranges"].should eq("bytes")
      response.headers["Content-Length"].should eq("1000")
      response.headers["ETag"].should start_with('"')
      response.body.should eq(RANGE_SPEC_BODY)
    end
  end

  it "answers bytes=a-b, bytes=a- and bytes=-n with 206" do
    Saci::TestSession.serve(range_router, config: range_config) do |app|
      first = app.get("/data.bin", range_headers("bytes=10-19"))
      first.status_code.should eq(206)
      first.headers["Content-Range"].should eq("bytes 10-19/1000")
      first.headers["Content-Length"].should eq("10")
      first.body.should eq(RANGE_SPEC_BODY[10, 10])

      open = app.get("/data.bin", range_headers("bytes=995-"))
      open.status_code.should eq(206)
      open.headers["Content-Range"].should eq("bytes 995-999/1000")
      open.body.should eq(RANGE_SPEC_BODY[995..])

      suffix = app.get("/data.bin", range_headers("bytes=-3"))
      suffix.status_code.should eq(206)
      suffix.headers["Content-Range"].should eq("bytes 997-999/1000")
      suffix.body.should eq(RANGE_SPEC_BODY[997..])
    end
  end

  it "answers unsatisfiable ranges with 416 and the full size" do
    Saci::TestSession.serve(range_router, config: range_config) do |app|
      response = app.get("/data.bin", range_headers("bytes=1000-1010"))
      response.status_code.should eq(416)
      response.headers["Content-Range"].should eq("bytes */1000")
      response.body.should be_empty

      empty = app.get("/empty.bin", range_headers("bytes=0-"))
      empty.status_code.should eq(416)
      empty.headers["Content-Range"].should eq("bytes */0")
    end
  end

  it "sends the whole file for malformed or multiple ranges" do
    Saci::TestSession.serve(range_router, config: range_config) do |app|
      malformed = app.get("/data.bin", range_headers("bytes=20-10"))
      malformed.status_code.should eq(200)
      malformed.body.should eq(RANGE_SPEC_BODY)

      multiple = app.get("/data.bin", range_headers("bytes=0-1,5-6"))
      multiple.status_code.should eq(200)
      multiple.headers["Content-Length"].should eq("1000")
    end
  end

  it "keeps the range only while If-Range still matches" do
    Saci::TestSession.serve(range_router, config: range_config) do |app|
      full = app.get("/data.bin")
      etag = full.headers["ETag"]
      last_modified = full.headers["Last-Modified"]

      app.get("/data.bin", range_headers("bytes=0-4", if_range: etag)).status_code.should eq(206)
      app.get("/data.bin", range_headers("bytes=0-4", if_range: last_modified)).status_code.should eq(206)

      stale = app.get("/data.bin", range_headers("bytes=0-4", if_range: %("other")))
      stale.status_code.should eq(200)
      stale.body.should eq(RANGE_SPEC_BODY)
      app.get("/data.bin", range_headers("bytes=0-4", if_range: "W/#{etag}")).status_code.should eq(200)
      app.get("/data.bin", range_headers("bytes=0-4", if_range: HTTP.format_time(Time.utc(2001, 1, 1)))).status_code.should eq(200)
    end
  end

  it "gives conditional requests precedence over ranges" do
    Saci::TestSession.serve(range_router, config: range_config) do |app|
      etag = app.get("/data.bin").headers["ETag"]
      cached = app.get("/data.bin", range_headers("bytes=0-4", if_none_match: etag))
      cached.status_code.should eq(304)
    end
  end

  it "answers HEAD with the headers GET would send and no body" do
    Saci::TestSession.serve(range_router, config: range_config) do |app|
      partial = app.head("/data.bin", range_headers("bytes=0-9"))
      partial.status_code.should eq(206)
      partial.headers["Content-Range"].should eq("bytes 0-9/1000")
      partial.headers["Content-Length"].should eq("10")
      partial.body.should be_empty

      full = app.head("/data.bin")
      full.status_code.should eq(200)
      full.headers["Accept-Ranges"].should eq("bytes")
      full.headers["Content-Length"].should eq("1000")
    end
  end
end

describe "send_file byte ranges" do
  it "serves ranges, validators and the inferred content type" do
    Saci::TestSession.serve(range_router, config: range_config) do |app|
      full = app.get("/files/show")
      full.status_code.should eq(200)
      full.headers["Content-Type"].should eq("application/vnd.pmtiles")
      full.headers["Content-Disposition"].should eq(%(inline; filename="city.pmtiles"))
      full.headers["Accept-Ranges"].should eq("bytes")
      full.headers["ETag"].should start_with('"')
      full.headers["Last-Modified"]?.should_not be_nil
      full.body.should eq(RANGE_SPEC_BODY)

      partial = app.get("/files/show", range_headers("bytes=-10", if_range: full.headers["ETag"]))
      partial.status_code.should eq(206)
      partial.headers["Content-Range"].should eq("bytes 990-999/1000")
      partial.body.should eq(RANGE_SPEC_BODY[990..])

      app.get("/files/show", range_headers("bytes=2000-")).status_code.should eq(416)

      head = app.head("/files/show", range_headers("bytes=0-1"))
      head.status_code.should eq(206)
      head.headers["Content-Length"].should eq("2")
      head.body.should be_empty
    end
  end

  it "never compresses a partial response" do
    Saci::TestSession.serve(range_router, config: range_config(compression: true)) do |app|
      partial = app.get("/files/geojson", HTTP::Headers{"Range" => "bytes=0-99", "Accept-Encoding" => "gzip"})
      partial.status_code.should eq(206)
      partial.headers["Content-Encoding"]?.should be_nil
      partial.headers["Content-Length"].should eq("100")
      partial.body.should eq(RANGE_SPEC_JSON[0, 100])
    end
  end

  it "drops Accept-Ranges and weakens the ETag when it compresses the full file" do
    Saci::TestSession.serve(range_router, config: range_config(compression: true)) do |app|
      full = app.get("/files/geojson", HTTP::Headers{"Accept-Encoding" => "gzip"})
      full.status_code.should eq(200)
      full.headers["Content-Type"].should eq("application/geo+json")
      full.headers["Content-Encoding"].should eq("gzip")
      full.headers["Accept-Ranges"]?.should be_nil
      full.headers["ETag"].should start_with("W/\"")
      Compress::Gzip::Reader.open(IO::Memory.new(full.body.to_slice), &.gets_to_end).should eq(RANGE_SPEC_JSON)

      binary = app.get("/files/show", HTTP::Headers{"Accept-Encoding" => "gzip"})
      binary.headers["Content-Encoding"]?.should be_nil
      binary.headers["Accept-Ranges"].should eq("bytes")
      binary.body.should eq(RANGE_SPEC_BODY)

      identity = app.get("/files/geojson", HTTP::Headers{"Accept-Encoding" => "identity"})
      identity.headers["Content-Encoding"]?.should be_nil
      identity.headers["Accept-Ranges"].should eq("bytes")
    end
  end

  it "omits the filename or the whole Content-Disposition on request" do
    Saci::TestSession.serve(range_router, config: range_config) do |app|
      inline = app.get("/files/inline-bare", range_headers("bytes=0-9"))
      inline.status_code.should eq(206)
      inline.headers["Content-Disposition"].should eq("inline")
      inline.headers["Content-Range"].should eq("bytes 0-9/1000")
      inline.headers["Accept-Ranges"].should eq("bytes")
      inline.body.should eq(RANGE_SPEC_BODY[0, 10])

      omitted = app.get("/files/no-disposition")
      omitted.status_code.should eq(200)
      omitted.headers.has_key?("Content-Disposition").should be_false
      omitted.headers["Accept-Ranges"].should eq("bytes")

      data = app.get("/files/data-inline")
      data.status_code.should eq(200)
      data.headers["Content-Disposition"].should eq("inline")
      data.headers["Content-Type"].should eq("text/plain")
      data.body.should eq("hello")
    end
  end

  it "checks If-Range against an ETag the action set" do
    Saci::TestSession.serve(range_router, config: range_config) do |app|
      tagged = app.get("/files/tagged", range_headers("bytes=0-1", if_range: %("v1")))
      tagged.status_code.should eq(206)
      tagged.headers["ETag"].should eq(%("v1"))
      tagged.headers["Content-Type"].should eq("application/x-custom")
      app.get("/files/tagged", range_headers("bytes=0-1", if_range: %("v0"))).status_code.should eq(200)
    end
  end

  it "keeps headers, HEAD and 304 behavior for send_file" do
    Saci::TestSession.serve(range_router, config: range_config) do |app|
      full = app.get("/files/cached")
      full.status_code.should eq(200)
      full.headers["Content-Type"].should eq("application/octet-stream")
      full.headers["Accept-Ranges"].should eq("bytes")
      full.headers["Content-Length"].should eq("1000")
      full.body.should eq(RANGE_SPEC_BODY)

      cached = app.get("/files/cached", HTTP::Headers{"If-None-Match" => full.headers["ETag"]})
      cached.status_code.should eq(304)
      cached.body.should be_empty

      head = app.head("/files/cached")
      head.status_code.should eq(200)
      head.headers["Content-Length"].should eq("1000")
      head.headers["Accept-Ranges"].should eq("bytes")
      head.body.should be_empty
    end
  end
end

describe Saci::Middleware::Compression::DeferredOutput do
  it "writes ineligible bodies straight through and buffers eligible ones" do
    middleware = Saci::Middleware::Compression.new(enabled: true, min_size: 1)

    binary = HTTP::Server::Response.new(IO::Memory.new)
    binary.headers["Content-Type"] = "application/vnd.pmtiles"
    inner = IO::Memory.new
    output = Saci::Middleware::Compression::DeferredOutput.new(middleware, binary, inner)
    output.write("abc".to_slice)
    inner.to_s.should eq("abc")
    output.buffered.should be_nil

    text = HTTP::Server::Response.new(IO::Memory.new)
    text.headers["Content-Type"] = "application/geo+json"
    inner = IO::Memory.new
    output = Saci::Middleware::Compression::DeferredOutput.new(middleware, text, inner)
    output.write("{}".to_slice)
    inner.to_s.should be_empty
    String.new(output.buffered.not_nil!).should eq("{}")
  end

  it "keeps small multi-write bodies compact and switches to a buffer at the threshold" do
    middleware = Saci::Middleware::Compression.new(enabled: true, min_size: 8)

    small = HTTP::Server::Response.new(IO::Memory.new)
    small.headers["Content-Type"] = "text/plain"
    inner = IO::Memory.new
    output = Saci::Middleware::Compression::DeferredOutput.new(middleware, small, inner)
    output.write("abc".to_slice)
    output.write("de".to_slice)
    inner.to_s.should be_empty
    String.new(output.buffered.not_nil!).should eq("abcde")

    crossing = HTTP::Server::Response.new(IO::Memory.new)
    crossing.headers["Content-Type"] = "text/plain"
    inner = IO::Memory.new
    output = Saci::Middleware::Compression::DeferredOutput.new(middleware, crossing, inner)
    output.write("abc".to_slice)
    output.write("defgh".to_slice)
    inner.to_s.should be_empty
    String.new(output.buffered.not_nil!).should eq("abcdefgh")
  end
end
