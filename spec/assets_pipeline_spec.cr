require "spec"
require "compress/gzip"
require "file_utils"
require "../src/saci"
require "../src/saci/cli/util"
require "../src/saci/cli/assets_command"
require "./support/spec_tmp"

private def assets_tmp(label : String) : String
  dir = File.join(SPEC_TMP, "saci-assets-#{label}-#{Random::Secure.hex(4)}")
  Dir.mkdir_p(dir)
  dir
end

private def with_app_env(value : String, &) : Nil
  previous = ENV["APP_ENV"]?
  ENV["APP_ENV"] = value
  begin
    yield
  ensure
    previous ? (ENV["APP_ENV"] = previous) : ENV.delete("APP_ENV")
  end
end

private def assets_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get("/hello") { |ctx, _params| ctx.response.print("hello") }
  end
end

DIGEST_64 = "a" * 64

describe "Saci::Middleware::Static cache headers" do
  it "defaults to no-cache in development and test, max-age elsewhere" do
    settings = Saci::Middleware::Static::Settings.new
    with_app_env("development") { settings.cache_control.should eq("no-cache") }
    with_app_env("test") { settings.cache_control.should eq("no-cache") }
    with_app_env("production") { settings.cache_control.should eq("public, max-age=3600") }
    settings.cache_control = "public, max-age=5"
    with_app_env("development") { settings.cache_control.should eq("public, max-age=5") }
    settings.cache_control = nil
    with_app_env("production") { settings.cache_control.should be_nil }
  end

  it "serves fingerprinted files as immutable in every environment" do
    root = assets_tmp("static")
    Dir.mkdir_p(File.join(root, "assets"))
    File.write(File.join(root, "assets", "app-#{DIGEST_64}.css"), "a{}")
    File.write(File.join(root, "assets", "app.css"), "a{}")
    config = Saci::Configuration.new
    config.public_file_server.root = root
    begin
      with_app_env("development") do
        Saci::TestSession.serve(assets_router, config: config) do |app|
          app.get("/assets/app-#{DIGEST_64}.css").headers["Cache-Control"].should eq("public, max-age=31536000, immutable")
          app.get("/assets/app.css").headers["Cache-Control"].should eq("no-cache")
        end
      end
      with_app_env("production") do
        Saci::TestSession.serve(assets_router, config: config) do |app|
          app.get("/assets/app.css").headers["Cache-Control"].should eq("public, max-age=3600")
        end
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "recognizes digested file names" do
    Saci::Middleware::Static.digested?("app-#{DIGEST_64}.css").should be_true
    Saci::Middleware::Static.digested?("images/logo-#{DIGEST_64}.png").should be_true
    Saci::Middleware::Static.digested?("app.css").should be_false
    Saci::Middleware::Static.digested?("app-1234.css").should be_false
  end
end

describe "Saci::Middleware::Static precompressed assets" do
  it "serves gzip variants with distinct validators, Vary, HEAD/Range and 304 support" do
    root = assets_tmp("static-gz")
    source = File.join(root, "src", "assets")
    output = File.join(root, "public", "assets")
    Dir.mkdir_p(source)
    script = "console.log('hello from precompressed');\n" * 100
    File.write(File.join(source, "app.js"), script)
    begin
      manifest = Saci::Assets.precompile(source, output)
      digested = manifest["app.js"]
      path = "/assets/#{digested}"
      original_json = File.join(output, digested)
      gz_json = "#{original_json}.gz"
      File.file?(gz_json).should be_true

      config = Saci::Configuration.new
      config.public_file_server.enabled = true
      config.public_file_server.root = File.join(root, "public")
      config.assets.enabled = false
      Saci::TestSession.serve(assets_router, config: config) do |app|
        gzip = app.get(path, HTTP::Headers{"Accept-Encoding" => "gzip"})
        gzip.status_code.should eq(200)
        gzip.headers["Content-Encoding"].should eq("gzip")
        gzip.headers["Content-Type"].not_nil!.should contain("javascript")
        gzip.headers["Vary"].not_nil!.should contain("Accept-Encoding")
        gzip.headers["Content-Length"].should eq(File.size(gz_json).to_s)
        gzip.body.bytesize.should eq(File.size(gz_json))
        Compress::Gzip::Reader.open(IO::Memory.new(gzip.body.to_slice), &.gets_to_end).should eq(script)
        gz_etag = gzip.headers["ETag"]

        identity = app.get(path, HTTP::Headers{"Accept-Encoding" => "identity"})
        identity.status_code.should eq(200)
        identity.headers["Content-Encoding"]?.should be_nil
        identity.body.should eq(script)
        identity.headers["Content-Length"].should eq(script.bytesize.to_s)
        identity.headers["ETag"].should_not eq(gz_etag)
        identity.headers["Vary"].not_nil!.should contain("Accept-Encoding")

        rejected = app.get(path, HTTP::Headers{"Accept-Encoding" => "gzip;q=0"})
        rejected.headers["Content-Encoding"]?.should be_nil
        rejected.body.should eq(script)

        cached = app.get(path, HTTP::Headers{"Accept-Encoding" => "gzip", "If-None-Match" => gz_etag})
        cached.status_code.should eq(304)
        cached.body.should be_empty

        crossed = app.get(path, HTTP::Headers{"Accept-Encoding" => "gzip", "If-None-Match" => identity.headers["ETag"]})
        crossed.status_code.should eq(200)
        crossed.headers["Content-Encoding"].should eq("gzip")

        head = app.head(path, HTTP::Headers{"Accept-Encoding" => "gzip"})
        head.status_code.should eq(200)
        head.body.should be_empty
        head.headers["Content-Encoding"].should eq("gzip")
        head.headers["Content-Length"].should eq(File.size(gz_json).to_s)
        head.headers["ETag"].should eq(gz_etag)

        range = app.get(path, HTTP::Headers{"Accept-Encoding" => "gzip", "Range" => "bytes=0-9"})
        range.status_code.should eq(206)
        range.headers["Content-Encoding"]?.should be_nil
        range.headers["Content-Range"].should eq("bytes 0-9/#{script.bytesize}")
        range.headers["Content-Length"].should eq("10")
        range.headers["ETag"].should eq(identity.headers["ETag"])
        range.body.should eq(script[0, 10])

        File.delete(gz_json)
        missing = app.get(path, HTTP::Headers{"Accept-Encoding" => "gzip"})
        missing.headers["Content-Encoding"]?.should be_nil
        missing.body.should eq(script)

        Compress::Gzip::Writer.open(gz_json) { |writer| writer << script }
        stamp = File.info(original_json).modification_time - 1.hour
        File.utime(stamp, stamp, gz_json)
        stale = app.get(path, HTTP::Headers{"Accept-Encoding" => "gzip"})
        stale.headers["Content-Encoding"]?.should be_nil
        stale.body.should eq(script)

        app.get("/assets/../secret.css.gz").status_code.should eq(404)
        app.get("/assets/%2e%2e/secret.css.gz").status_code.should eq(404)
        app.get("/assets/.hidden.js.gz").status_code.should eq(404)
      end
    ensure
      Saci::Assets.manifest_path = nil
      FileUtils.rm_rf(root)
    end
  end

  it "does not follow a .gz symlink outside the public root" do
    root = assets_tmp("static-gz-symlink")
    outside = assets_tmp("static-gz-outside")
    File.write(File.join(root, "app.js"), "console.log('safe');")
    File.write(File.join(outside, "escape.js.gz"), "outside payload")
    File.symlink(File.join(outside, "escape.js.gz"), File.join(root, "app.js.gz"))
    config = Saci::Configuration.new
    config.public_file_server.enabled = true
    config.public_file_server.root = root
    config.assets.enabled = false
    begin
      Saci::TestSession.serve(assets_router, config: config) do |app|
        response = app.get("/app.js", HTTP::Headers{"Accept-Encoding" => "gzip"})
        response.status_code.should eq(200)
        response.headers["Content-Encoding"]?.should be_nil
        response.body.should eq("console.log('safe');")
      end
    ensure
      FileUtils.rm_rf(root)
      FileUtils.rm_rf(outside)
    end
  end
end

describe "Saci::Middleware::FrameworkAssets precompressed" do
  it "serves a cached gzip body when compression is enabled and the client accepts it" do
    asset = Saci::FrameworkAssets.turbo_drive
    config = Saci::Configuration.new
    config.compression.enabled = true
    Saci::TestSession.serve(assets_router, config: config) do |app|
      zipped = app.get(asset.path, HTTP::Headers{"Accept-Encoding" => "gzip"})
      zipped.status_code.should eq(200)
      zipped.headers["Content-Encoding"].should eq("gzip")
      zipped.headers["Vary"].not_nil!.should contain("Accept-Encoding")
      zipped.headers["Content-Type"].should eq(Saci::FrameworkAssets::CONTENT_TYPE)
      zipped.headers["X-Content-Type-Options"].should eq("nosniff")
      zipped.headers["ETag"].should eq(%(W/#{asset.etag}))
      zipped.headers["Content-Length"].should eq(asset.gz_body.bytesize.to_s)
      zipped.body.bytesize.should eq(asset.gz_body.bytesize)
      Compress::Gzip::Reader.open(IO::Memory.new(zipped.body.to_slice), &.gets_to_end).should eq(asset.body)

      cached = app.get(asset.path, HTTP::Headers{"Accept-Encoding" => "gzip", "If-None-Match" => zipped.headers["ETag"]})
      cached.status_code.should eq(304)
      cached.body.should be_empty

      identity = app.get(asset.path, HTTP::Headers{"Accept-Encoding" => "identity"})
      identity.status_code.should eq(200)
      identity.headers["Content-Encoding"]?.should be_nil
      identity.headers["ETag"].should eq(asset.etag)
      identity.headers["Content-Length"].should eq(asset.body.bytesize.to_s)
      identity.body.should eq(asset.body)

      head = app.head(asset.path, HTTP::Headers{"Accept-Encoding" => "gzip"})
      head.status_code.should eq(200)
      head.body.should be_empty
      head.headers["Content-Encoding"].should eq("gzip")
      head.headers["Content-Length"].should eq(asset.gz_body.bytesize.to_s)
    end

    off = Saci::Configuration.new
    Saci::TestSession.serve(assets_router, config: off) do |app|
      plain = app.get(asset.path, HTTP::Headers{"Accept-Encoding" => "gzip"})
      plain.status_code.should eq(200)
      plain.headers["Content-Encoding"]?.should be_nil
      plain.body.should eq(asset.body)
    end
  end
end

describe Saci::Middleware::DevAssets do
  it "serves src/assets under /assets with no-cache in development" do
    source = assets_tmp("dev-source")
    public_root = assets_tmp("dev-public")
    File.write(File.join(source, "application.css"), "body{}")
    Dir.mkdir_p(File.join(source, "images"))
    File.write(File.join(source, "images", "logo.svg"), "<svg/>")
    File.write(File.join(source, ".secret"), "x")
    Dir.mkdir_p(File.join(public_root, "assets"))
    File.write(File.join(public_root, "assets", "legacy.css"), "legacy{}")
    config = Saci::Configuration.new
    config.assets.source = source
    config.public_file_server.root = public_root
    begin
      with_app_env("development") do
        Saci::TestSession.serve(assets_router, config: config) do |app|
          css = app.get("/assets/application.css")
          css.status_code.should eq(200)
          css.body.should eq("body{}")
          css.headers["Content-Type"].should contain("text/css")
          css.headers["Cache-Control"].should eq("no-cache")
          app.get("/assets/application.css", HTTP::Headers{"If-None-Match" => css.headers["ETag"]}).status_code.should eq(304)
          app.get("/assets/images/logo.svg").body.should eq("<svg/>")
          app.get("/assets/.secret").status_code.should eq(404)
          app.get("/assets/../#{File.basename(public_root)}").status_code.should eq(404)
          # Misses fall through to public/ and then the router.
          app.get("/assets/legacy.css").body.should eq("legacy{}")
          app.get("/hello").body.should eq("hello")
        end
      end
    ensure
      FileUtils.rm_rf(source)
      FileUtils.rm_rf(public_root)
    end
  end

  it "caches gzip bodies in memory for dev assets when compression is enabled" do
    source = assets_tmp("dev-gzip-source")
    public_root = assets_tmp("dev-gzip-public")
    css = ".dev { color: red; padding: 4px; }\n" * 100
    updated = ".dev { color: blue; margin: 2px; }\n" * 100
    File.write(File.join(source, "application.css"), css)
    File.write(File.join(source, "logo.png"), "not really png" * 100)
    config = Saci::Configuration.new
    config.assets.source = source
    config.public_file_server.root = public_root
    config.compression.enabled = true
    config.compression.min_size = 64
    begin
      with_app_env("development") do
        Saci::TestSession.serve(assets_router, config: config) do |app|
          zipped = app.get("/assets/application.css", HTTP::Headers{"Accept-Encoding" => "gzip"})
          zipped.status_code.should eq(200)
          zipped.headers["Content-Encoding"].should eq("gzip")
          zipped.headers["Vary"].not_nil!.should contain("Accept-Encoding")
          zipped.headers["Cache-Control"].should eq("no-cache")
          zipped.headers["Content-Type"].should contain("text/css")
          decompressed = Compress::Gzip::Reader.open(IO::Memory.new(zipped.body.to_slice), &.gets_to_end)
          decompressed.should eq(css)
          zipped.headers["Content-Length"].should eq(zipped.body.bytesize.to_s)

          identity = app.get("/assets/application.css", HTTP::Headers{"Accept-Encoding" => "identity"})
          identity.headers["Content-Encoding"]?.should be_nil
          identity.body.should eq(css)
          identity.headers["ETag"].should_not eq(zipped.headers["ETag"])

          cached = app.get("/assets/application.css", HTTP::Headers{"Accept-Encoding" => "gzip", "If-None-Match" => zipped.headers["ETag"]})
          cached.status_code.should eq(304)
          cached.body.should be_empty

          head = app.head("/assets/application.css", HTTP::Headers{"Accept-Encoding" => "gzip"})
          head.status_code.should eq(200)
          head.body.should be_empty
          head.headers["Content-Encoding"].should eq("gzip")
          head.headers["Content-Length"].should eq(zipped.body.bytesize.to_s)

          range = app.get("/assets/application.css", HTTP::Headers{"Accept-Encoding" => "gzip", "Range" => "bytes=0-4"})
          range.status_code.should eq(206)
          range.headers["Content-Encoding"]?.should be_nil
          range.body.should eq(css[0, 5])

          binary = app.get("/assets/logo.png", HTTP::Headers{"Accept-Encoding" => "gzip"})
          binary.headers["Content-Encoding"]?.should be_nil
          binary.body.should eq("not really png" * 100)

          File.write(File.join(source, "application.css"), updated)
          stamp = File.info(File.join(source, "application.css")).modification_time + 2.seconds
          File.utime(stamp, stamp, File.join(source, "application.css"))
          refreshed = app.get("/assets/application.css", HTTP::Headers{"Accept-Encoding" => "gzip"})
          Compress::Gzip::Reader.open(IO::Memory.new(refreshed.body.to_slice), &.gets_to_end).should eq(updated)
        end
      end

      config.compression.enabled = false
      with_app_env("development") do
        Saci::TestSession.serve(assets_router, config: config) do |app|
          plain = app.get("/assets/application.css", HTTP::Headers{"Accept-Encoding" => "gzip"})
          plain.headers["Content-Encoding"]?.should be_nil
          plain.body.should eq(updated)
        end
      end
    ensure
      FileUtils.rm_rf(source)
      FileUtils.rm_rf(public_root)
    end
  end

  it "stays off in production unless enabled" do
    source = assets_tmp("dev-prod")
    File.write(File.join(source, "application.css"), "body{}")
    config = Saci::Configuration.new
    config.assets.source = source
    config.public_file_server.root = File.join(source, "missing-public")
    begin
      with_app_env("production") do
        config.assets.active?.should be_false
        config.assets.enabled = true
        config.assets.active?.should be_true
      end
    ensure
      FileUtils.rm_rf(source)
    end
  end
end

private def static_gzip_get(static : Saci::Middleware::Static, path : String) : {Int32, String?, String}
  io = IO::Memory.new
  response = HTTP::Server::Response.new(io)
  request = HTTP::Request.new("GET", path, HTTP::Headers{"Accept-Encoding" => "gzip"})
  context = HTTP::Server::Context.new(request, response)
  served = static.try_serve(context, path)
  status = response.status_code
  encoding = response.headers["Content-Encoding"]?
  response.close
  return {404, nil, ""} unless served
  raw = io.to_s
  separator = raw.index("\r\n\r\n")
  body = separator ? raw[(separator + 4)..] : ""
  {status, encoding, body}
end

describe "Saci::Middleware::Static memory gzip cache" do
  it "compresses concurrently without losing entries or exceeding the cap" do
    root = assets_tmp("memory-gzip-concurrency")
    files = {} of String => String
    140.times do |i|
      name = "asset#{i}.css"
      body = ".asset#{i} { color: red; padding: #{i}px; }\n" * 80
      File.write(File.join(root, name), body)
      files[name] = body
    end
    config = Saci::Configuration.new
    config.compression.enabled = true
    config.compression.min_size = 64
    static = Saci::Middleware::Static.new(root)
    static.settings.memory_gzip = config.compression
    begin
      done = Channel(Exception?).new(16)
      16.times do |worker|
        spawn do
          begin
            files.each_with_index do |(name, body), index|
              next unless index % 16 == worker
              status, encoding, payload = static_gzip_get(static, "/#{name}")
              raise "#{name}: status #{status}" unless status == 200
              raise "#{name}: encoding #{encoding.inspect}" unless encoding == "gzip"
              decompressed = Compress::Gzip::Reader.open(IO::Memory.new(payload.to_slice), &.gets_to_end)
              raise "#{name}: body mismatch" unless decompressed == body
            end
            done.send(nil)
          rescue ex
            done.send(ex)
          end
        end
      end
      16.times { if ex = done.receive
        raise ex
      end }
      static.__saci_memory_gzip_cache_size.should be <= 128
      static.__saci_memory_gzip_cache_size.should be > 0

      capped = Saci::Middleware::Static.new(root)
      capped.settings.memory_gzip = config.compression
      128.times do |i|
        status, encoding, _ = static_gzip_get(capped, "/asset#{i}.css")
        status.should eq(200)
        encoding.should eq("gzip")
      end
      capped.__saci_memory_gzip_cache_size.should eq(128)
      status, encoding, _ = static_gzip_get(capped, "/asset128.css")
      status.should eq(200)
      encoding.should eq("gzip")
      capped.__saci_memory_gzip_cache_size.should eq(1)

      fresh = Saci::Middleware::Static.new(root)
      fresh.settings.memory_gzip = config.compression
      expected_body = files["asset0.css"]
      results = Channel(Tuple(Int32, String?, String) | Exception).new(16)
      16.times do
        spawn do
          begin
            status, encoding, payload = static_gzip_get(fresh, "/asset0.css")
            decompressed = Compress::Gzip::Reader.open(IO::Memory.new(payload.to_slice), &.gets_to_end)
            results.send({status, encoding, decompressed})
          rescue ex
            results.send(ex)
          end
        end
      end
      16.times do
        result = results.receive
        raise result if result.is_a?(Exception)
        status, encoding, decompressed = result.as(Tuple(Int32, String?, String))
        status.should eq(200)
        encoding.should eq("gzip")
        decompressed.should eq(expected_body)
      end
      fresh.__saci_memory_gzip_cache_size.should eq(1)
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

describe "Saci::Assets manifest cache concurrency" do
  it "serves concurrent manifest and revision reads identically" do
    root = assets_tmp("manifest-concurrency")
    source = File.join(root, "src", "assets")
    output = File.join(root, "public", "assets")
    Dir.mkdir_p(source)
    File.write(File.join(source, "app.css"), "body{}")
    begin
      manifest = Saci::Assets.precompile(source, output)
      expected = manifest["app.css"]
      done = Channel(Exception?).new(16)
      16.times do
        spawn do
          begin
            300.times do
              Saci::Assets.manifest["app.css"]?.should eq(expected)
              Saci::Assets.revision.should be >= 1_u64
            end
            done.send(nil)
          rescue ex
            done.send(ex)
          end
        end
      end
      16.times { if ex = done.receive
        raise ex
      end }
    ensure
      Saci::Assets.manifest_path = nil
      FileUtils.rm_rf(root)
    end
  end
end

describe "Saci::Assets.precompile / clobber" do
  it "writes digested and plain copies plus a manifest, then removes only its output" do
    root = assets_tmp("precompile")
    source = File.join(root, "src", "assets")
    output = File.join(root, "public", "assets")
    Dir.mkdir_p(File.join(source, "images"))
    File.write(File.join(source, "application.css"), "body{}")
    File.write(File.join(source, "images", "logo.svg"), "<svg/>")
    Dir.mkdir_p(output)
    File.write(File.join(output, "stale-#{DIGEST_64}.css"), "old")
    File.write(File.join(output, "hand-written.txt"), "keep me")
    File.write(File.join(output, ".manifest.json"), %({"stale.css":"stale-#{DIGEST_64}.css"}))
    begin
      manifest = Saci::Assets.precompile(source, output)
      manifest.keys.sort.should eq(["application.css", "images/logo.svg"])
      digested = manifest["application.css"]
      digested.should match(/\Aapplication-[0-9a-f]{64}\.css\z/)
      File.read(File.join(output, digested)).should eq("body{}")
      File.read(File.join(output, "application.css")).should eq("body{}")
      File.exists?(File.join(output, "images", "logo.svg")).should be_true
      File.exists?(File.join(output, "stale-#{DIGEST_64}.css")).should be_false
      Saci::Assets.asset_path("application.css").should eq("/assets/#{digested}")

      Saci::Assets.clobber(output, source).should eq(5)
      File.read(File.join(output, "hand-written.txt")).should eq("keep me")
      Dir.children(output).should eq(["hand-written.txt"])
      Saci::Assets.asset_path("application.css").should eq("/assets/application.css")
    ensure
      Saci::Assets.manifest_path = nil
      FileUtils.rm_rf(root)
    end
  end

  it "writes gzip siblings for compressible files of at least 1 KB and removes them on clobber" do
    root = assets_tmp("precompile-gzip")
    source = File.join(root, "src", "assets")
    output = File.join(root, "public", "assets")
    Dir.mkdir_p(source)
    big_text = "compress me please\n" * 100
    compressible = {
      "app.js"      => big_text,
      "app.css"     => big_text,
      "logo.svg"    => big_text,
      "data.json"   => big_text,
      "app.js.map"  => big_text,
      "notes.txt"   => big_text,
      "page.html"   => big_text,
      "feed.xml"    => big_text,
      "mod.wasm"    => big_text,
      "favicon.ico" => big_text,
      "small.js"    => "tiny()",
      "photo.png"   => big_text,
      "font.woff2"  => big_text,
    }
    compressible.each { |name, body| File.write(File.join(source, name), body) }
    begin
      manifest = Saci::Assets.precompile(source, output)
      manifest.each do |logical, digested|
        [File.join(output, digested), File.join(output, logical)].each do |path|
          gz = "#{path}.gz"
          if {"app.js", "app.css", "logo.svg", "data.json", "app.js.map", "notes.txt", "page.html", "feed.xml", "mod.wasm", "favicon.ico"}.includes?(logical)
            File.file?(gz).should be_true
            File.info(gz).modification_time.should be >= File.info(path).modification_time
            Compress::Gzip::Reader.open(File.open(gz)) do |reader|
              reader.gets_to_end.should eq(compressible[logical])
            end
          else
            File.exists?(gz).should be_false
          end
        end
      end

      removed = Saci::Assets.clobber(output, source)
      removed.should eq(manifest.size * 2 + 10 * 2 + 1)
      File.exists?(output).should be_false
    ensure
      Saci::Assets.manifest_path = nil
      FileUtils.rm_rf(root)
    end
  end

  it "cleans up stale gzip siblings when a file changes or drops below the threshold" do
    root = assets_tmp("precompile-stale-gz")
    source = File.join(root, "src", "assets")
    output = File.join(root, "public", "assets")
    Dir.mkdir_p(source)
    File.write(File.join(source, "app.js"), "first version\n" * 100)
    begin
      first = Saci::Assets.precompile(source, output)
      old_digested = File.join(output, first["app.js"])
      File.file?("#{old_digested}.gz").should be_true
      File.file?(File.join(output, "app.js.gz")).should be_true

      File.write(File.join(source, "app.js"), "tiny()")
      second = Saci::Assets.precompile(source, output)
      second["app.js"].should_not eq(first["app.js"])
      File.exists?("#{old_digested}.gz").should be_false
      File.exists?(File.join(output, "app.js.gz")).should be_false
      File.file?(File.join(output, second["app.js"])).should be_true
    ensure
      Saci::Assets.manifest_path = nil
      FileUtils.rm_rf(root)
    end
  end

  it "refuses overlapping or missing directories" do
    root = assets_tmp("precompile-bad")
    begin
      expect_raises(ArgumentError, /does not exist/) { Saci::Assets.precompile(File.join(root, "nope"), File.join(root, "out")) }
      expect_raises(ArgumentError, /separate directories/) { Saci::Assets.precompile(root, root) }
      expect_raises(ArgumentError, /separate directories/) { Saci::Assets.precompile(root, File.join(root, "out")) }
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "is driven by saci assets:precompile and assets:clobber" do
    root = assets_tmp("precompile-cli")
    Dir.mkdir_p(File.join(root, "src", "assets"))
    File.write(File.join(root, "src", "assets", "app.js"), "go()")
    begin
      Dir.cd(root) do
        Saci::CLI::AssetsCommand.run([] of String, "precompile").should eq(0)
        Dir.glob("public/assets/app-*.js").size.should eq(1)
        File.exists?("public/assets/.manifest.json").should be_true
        Saci::CLI::AssetsCommand.run([] of String, "clobber").should eq(0)
        Dir.exists?("public/assets").should be_false
        expect_raises(Saci::CLI::Error, /does not exist/) do
          Saci::CLI::AssetsCommand.run(["--source", "missing"], "precompile")
        end
      end
    ensure
      Saci::Assets.manifest_path = nil
      FileUtils.rm_rf(root)
    end
  end
end
