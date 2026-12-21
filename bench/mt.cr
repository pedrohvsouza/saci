ENV["APP_ENV"] = "test"
ENV["SECRET_KEY_BASE"] = "0123456789abcdef" * 4
ENV["SACI_LOG_SETUP"] = "0"

require "../src/saci"
require "file_utils"

QUICK  = ARGV.includes?("--quick") || ENV["SACI_BENCH_QUICK"]? == "1"
FIBERS = 8

Saci.enable_multithreading!

class BenchMtAccount < Saci::Record::Base
  table "bench_mt_accounts"
  column id : Int64, primary: true
  column email : String
  column name : String
  column active : Bool
end

class BenchMtPost < Saci::Record::Base
  table "bench_mt_posts"
  column id : Int64, primary: true
  column title : String
  column bench_mt_account_id : Int64

  belongs_to :bench_mt_account, class_name: "BenchMtAccount", foreign_key: "bench_mt_account_id"
end

class BenchMtSink < IO
  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
  end
end

DB_PATH = "/tmp/opencode/saci_mt_bench_#{Process.pid}.db"
File.delete(DB_PATH) if File.exists?(DB_PATH)
Saci::Record.connect("sqlite3://#{DB_PATH}")
Saci.log_queries = false

ASSET_ROOT    = "/tmp/opencode/saci_mt_assets_#{Process.pid}"
FileUtils.rm_rf(ASSET_ROOT)
Dir.mkdir_p(File.join(ASSET_ROOT, "public", "assets"))
MANIFEST_PATH = File.join(ASSET_ROOT, "public", "assets", ".manifest.json")
File.write(MANIFEST_PATH, %({"application.js":"application-#{"a" * 64}.js"}))
Saci::Assets.configure(root: ASSET_ROOT, manifest_path: MANIFEST_PATH)

Saci::Importmap.draw do |map|
  map.pin "application", to: "app/javascript/application.js", preload: true
  map.pin "turbo", to: "vendor/javascript/turbo.js"
  map.pin "admin", to: "app/javascript/admin.js", preload: true, group: :admin
end

Saci::Stimulus.draw do |map|
  map.controller "hello", path: "controllers/hello_controller"
  map.controller "world", path: "controllers/world_controller"
end

STATIC_ROOT        = "/tmp/opencode/saci_mt_static_#{Process.pid}"
FileUtils.rm_rf(STATIC_ROOT)
Dir.mkdir_p(STATIC_ROOT)
STATIC_CSS = ".mt { color: red; padding: 4px; }\n" * 200
File.write(File.join(STATIC_ROOT, "app.css"), STATIC_CSS)
STATIC_COMPRESSION = Saci::Middleware::Compression::Settings.new
STATIC_COMPRESSION.enabled = true
STATIC_COMPRESSION.min_size = 64
STATIC = Saci::Middleware::Static.new(STATIC_ROOT)
STATIC.settings.memory_gzip = STATIC_COMPRESSION

COOKIE_PAYLOAD   = "bench-mt-session-payload"
ENCRYPTED_COOKIE = Saci::Cookies.encrypt(COOKIE_PAYLOAD)
Saci::Record::Encryption.primary_key = "bench-mt-encryption-key"

{% if flag?(:execution_context) %}
  def run_fibers(iterations : Int32, &body : ->) : Float64
    done = Channel(Exception?).new(FIBERS)
    started = Time.instant
    ctx = Fiber::ExecutionContext.default
    FIBERS.times do
      ctx.external_enqueue(Fiber.new(nil, ctx) do
        begin
          iterations.times { body.call }
          done.send(nil)
        rescue ex
          done.send(ex)
        end
      end)
    end
    FIBERS.times do
      if ex = done.receive
        raise ex
      end
    end
    (Time.instant - started).total_seconds
  end
{% else %}
  def run_fibers(iterations : Int32, &body : ->) : Float64
    done = Channel(Exception?).new(FIBERS)
    started = Time.instant
    FIBERS.times do
      spawn do
        begin
          iterations.times { body.call }
          done.send(nil)
        rescue ex
          done.send(ex)
        end
      end
    end
    FIBERS.times do
      if ex = done.receive
        raise ex
      end
    end
    (Time.instant - started).total_seconds
  end
{% end %}

def measure(name : String, iterations : Int32, warmup : Int32 = 1, &block : ->)
  warmup.times { block.call }
  n = QUICK ? [iterations // 2, 1].max : iterations
  total = FIBERS * n

  GC.collect
  before = GC.stats.total_bytes
  elapsed = run_fibers(n) { block.call }
  bytes = (GC.stats.total_bytes - before).to_f / total

  best = total / elapsed
  3.times do
    ops = total / run_fibers(n) { block.call }
    best = ops if ops > best
  end
  puts "%s\tbytes/op=%.1f\tops/s=%.1f" % [name, bytes, best]
end

measure("sql cache hit", 32_000, 10) do
  BenchMtAccount.where(id: 42_i64).limit(1).to_sql
end

measure("importmap_tags hit", 8_000, 5) do
  Saci::Importmap.importmap_tags
end

measure("stimulus_tags hit", 80_000, 5) do
  Saci::Stimulus.stimulus_tags
end

measure("static memory gzip hit", 1_500, 2) do
  response = HTTP::Server::Response.new(BenchMtSink.new)
  request = HTTP::Request.new("GET", "/app.css", HTTP::Headers{"Accept-Encoding" => "gzip"})
  context = HTTP::Server::Context.new(request, response)
  STATIC.try_serve(context, "/app.css")
  response.close
end

measure("assets manifest hit", 10_000, 5) do
  Saci::Assets.manifest["application.js"]?
end

measure("cookies decrypt hit", 200_000, 5) do
  Saci::Cookies.decrypt(ENCRYPTED_COOKIE)
end

measure("record adapter lookup", 400_000, 5) do
  Saci::Record.adapter_of(BenchMtAccount.connection)
end

measure("encryption key hit", 1_600_000, 5) do
  Saci::Record::Encryption.primary_aes_key
end

measure("inverse name hit", 1_200_000, 5) do
  Saci::Record.inverse_name(BenchMtPost, "bench_mt_accounts", "bench_mt_account_id")
end

File.delete(DB_PATH) if File.exists?(DB_PATH)
FileUtils.rm_rf(ASSET_ROOT)
FileUtils.rm_rf(STATIC_ROOT)
