ENV["APP_ENV"] = "test"
ENV["SECRET_KEY_BASE"] = "0123456789abcdef" * 4
ENV["SACI_LOG_SETUP"] = "0"

require "file_utils"
require "../src/saci"

class BenchAssetsLogBackend < ::Log::Backend
  def initialize
    super(::Log::DispatchMode::Direct)
  end

  def write(entry : ::Log::Entry) : Nil
  end
end

class BenchAssetsController < Saci::Controller
  def small
    render json: {ok: true}
  end
end

Saci.logger = ::Log.new("saci", BenchAssetsLogBackend.new, ::Log::Severity::Info)
Saci.log_requests = true

BENCH_ROOT = File.join("/tmp/opencode", "saci-assets-bench-#{Process.pid}")
FileUtils.rm_rf(BENCH_ROOT)
SOURCE = File.join(BENCH_ROOT, "src", "assets")
OUTPUT = File.join(BENCH_ROOT, "public", "assets")
Dir.mkdir_p(SOURCE)

def build_asset(kind : String, target : Int32) : String
  suffix = kind == "js" ? ".js" : ".css"
  String.build(target + 128) do |io|
    i = 0
    while io.bytesize < target
      if kind == "js"
        io << "export function helper_#{i}(value) { return value + #{i * 7 % 97}; }\n"
      else
        io << ".rule-#{i} { margin: #{i % 53}px; padding: #{i % 17}px; color: #1a#{i % 255}a; }\n"
      end
      i += 1
    end
  end
end

File.write(File.join(SOURCE, "application.js"), build_asset("js", 100 * 1024))
File.write(File.join(SOURCE, "application.css"), build_asset("css", 30 * 1024))
MANIFEST = Saci::Assets.precompile(SOURCE, OUTPUT)
JS_PATH  = "/assets/#{MANIFEST["application.js"]}"
CSS_PATH = "/assets/#{MANIFEST["application.css"]}"

ROUTER = Saci::Router.new.draw do |r|
  r.get "/small.json", BenchAssetsController, :small
end

CONFIG = Saci::Configuration.new
CONFIG.public_file_server.root = File.join(BENCH_ROOT, "public")
CONFIG.public_file_server.cache_control = "public, max-age=31536000, immutable"
CONFIG.assets.source = SOURCE
CONFIG.compression.enabled = true
CONFIG.compression.min_size = 1024

HANDLER = Saci::Application.new(ROUTER, CONFIG).handler

GZIP_HEADERS = HTTP::Headers{"Accept-Encoding" => "gzip"}

class BenchAssetsSink < IO
  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
  end
end

def bench_assets_context(response : HTTP::Server::Response, path : String, headers : HTTP::Headers? = nil) : HTTP::Server::Context
  response.reset
  request = HTTP::Request.new("GET", path, headers || HTTP::Headers.new)
  HTTP::Server::Context.new(request, response)
end

SCENARIOS = [
  {"static js gzip", ->(response : HTTP::Server::Response) { bench_assets_context(response, JS_PATH, GZIP_HEADERS) }},
  {"static js identity", ->(response : HTTP::Server::Response) { bench_assets_context(response, JS_PATH) }},
  {"static css gzip", ->(response : HTTP::Server::Response) { bench_assets_context(response, CSS_PATH, GZIP_HEADERS) }},
  {"static css identity", ->(response : HTTP::Server::Response) { bench_assets_context(response, CSS_PATH) }},
  {"small json gzip", ->(response : HTTP::Server::Response) { bench_assets_context(response, "/small.json", GZIP_HEADERS) }},
  {"framework js gzip", ->(response : HTTP::Server::Response) { bench_assets_context(response, Saci::FrameworkAssets.turbo_drive.path, GZIP_HEADERS) }},
  {"framework js identity", ->(response : HTTP::Server::Response) { bench_assets_context(response, Saci::FrameworkAssets.turbo_drive.path) }},
  {"dev js gzip", ->(response : HTTP::Server::Response) { bench_assets_context(response, "/assets/application.js", GZIP_HEADERS) }},
]

def bench_assets_measure(scenario_name : String, builder : Proc(HTTP::Server::Response, HTTP::Server::Context))
  response = HTTP::Server::Response.new(BenchAssetsSink.new)
  run = ->(ctx : HTTP::Server::Context) {
    HANDLER.call(ctx)
    ctx.response.close
  }
  warmup = 100
  n = 1000
  warmup.times { run.call(builder.call(response)) }

  GC.collect
  before = GC.stats.total_bytes
  n.times { run.call(builder.call(response)) }
  bytes_per_op = (GC.stats.total_bytes - before).to_f / n

  best_ops = 0.0
  3.times do
    start = Time.instant
    n.times { run.call(builder.call(response)) }
    elapsed = (Time.instant - start).total_seconds
    ops = n / elapsed
    best_ops = ops if ops > best_ops
  end

  puts "#{scenario_name}\tbytes/op=#{bytes_per_op.round(2)}\tops/s=#{best_ops.round(2)}"
end

SCENARIOS.each { |name, builder| bench_assets_measure(name, builder) }
FileUtils.rm_rf(BENCH_ROOT)
