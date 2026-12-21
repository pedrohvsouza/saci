ENV["APP_ENV"] = "test"
ENV["SECRET_KEY_BASE"] = "0123456789abcdef" * 4
ENV["SACI_LOG_SETUP"] = "0"

require "../src/saci"

QUICK = ARGV.includes?("--quick") || ENV["SACI_BENCH_QUICK"]? == "1"

class BenchLeftoversLogBackend < ::Log::Backend
  def initialize
    super(::Log::DispatchMode::Direct)
  end

  def write(entry : ::Log::Entry) : Nil
  end
end

class BenchLeftoversController < Saci::Controller
  def show
    render text: "ok"
  end
end

class BenchLeftoversSink < IO
  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
  end
end

Saci.logger = ::Log.new("saci", BenchLeftoversLogBackend.new, ::Log::Severity::Info)
Saci.log_requests = false

ROUTER = Saci::Router.new.draw do |r|
  r.get "/bench", BenchLeftoversController, :show
end

CONFIG = Saci::Configuration.new
CONFIG.public_file_server.enabled = false
CONFIG.assets.enabled = false

HANDLER = Saci::Application.new(ROUTER, CONFIG).handler

def bench_leftovers_context(response : HTTP::Server::Response) : HTTP::Server::Context
  response.reset
  request = HTTP::Request.new("GET", "/bench")
  HTTP::Server::Context.new(request, response)
end

def measure(name : String, iterations : Int32, warmup : Int32 = iterations, & : -> Nil)
  warmup.times { yield }
  GC.collect
  before = GC.stats.total_bytes
  iterations.times { yield }
  bytes = (GC.stats.total_bytes - before).to_f64 / iterations

  best_ops = 0.0
  3.times do
    started = Time.instant
    iterations.times { yield }
    elapsed = (Time.instant - started).total_seconds
    ops = iterations / elapsed
    best_ops = ops if ops > best_ops
  end

  puts "%s\tbytes/op=%.1f\tops/s=%.1f" % [name, bytes, best_ops]
end

# 1. Request through the full stack with secure headers applied.
request_response = HTTP::Server::Response.new(BenchLeftoversSink.new)
request_iterations = QUICK ? 500 : 1500
measure("request_secure_headers", request_iterations, warmup: 100) do
  ctx = bench_leftovers_context(request_response)
  HANDLER.call(ctx)
  ctx.response.close
end

# 2. Secrets.sign + Secrets.verify_signed round trip.
signed_payload = %({"id":"42","cls":"BenchUser","pur":"login","exp":1893456000})
sign_iterations = QUICK ? 10_000 : 20_000
sign_verified = false
measure("secrets_sign_verify", sign_iterations, warmup: 1_000) do
  unsigned = Saci::Secrets.sign(signed_payload)
  sign_verified = Saci::Secrets.verify_signed(unsigned) == signed_payload
end
raise "sign/verify round trip failed" unless sign_verified

# 3. Request with request logging enabled and fiber-local tags.
Saci.log_requests = true
measure("request_structured_logging_tags", request_iterations, warmup: 100) do
  ctx = bench_leftovers_context(request_response)
  HANDLER.call(ctx)
  ctx.response.close
end
Saci.log_requests = false

# 4. 100 instrumented queries without and with a subscriber.
db = DB.open("sqlite3::memory:")
Saci.log_queries = false
Saci::Notifications.unsubscribe_all
query_iterations = QUICK ? 40 : 80
measure("queries_100_no_subscriber", query_iterations, warmup: 5) do
  100.times do
    Saci::Record.query_compat(db, "SELECT 1") { |_rs| }
  end
end
subscriber_events = 0
subscription = Saci::Notifications.subscribe("sql.saci") { |_event| subscriber_events += 1 }
measure("queries_100_with_subscriber", query_iterations, warmup: 5) do
  100.times do
    Saci::Record.query_compat(db, "SELECT 1") { |_rs| }
  end
end
raise "expected sql.saci subscriber events" unless subscriber_events >= 100
Saci::Notifications.unsubscribe(subscription)
db.close

# 5. HTTPRange.send_file for a small and a large file.
dir = "/tmp/opencode/saci-leftovers-bench-#{Process.pid}"
Dir.mkdir_p(dir)
small_path = File.join(dir, "small.bin")
large_path = File.join(dir, "large.bin")
small_body = Bytes.new(2 * 1024) { |i| (i % 251).to_u8 }
large_body = Bytes.new(200 * 1024) { |i| (i % 251).to_u8 }
File.write(small_path, small_body)
File.write(large_path, large_body)

file_response = HTTP::Server::Response.new(BenchLeftoversSink.new)
file_request = HTTP::Request.new("GET", "/file")
file_iterations = QUICK ? 300 : 1000

measure("send_file_2kb", file_iterations, warmup: 50) do
  file_response.reset
  Saci::HTTPRange.send_file(file_request, file_response, small_path, small_body.size.to_i64)
  file_response.close
end

measure("send_file_200kb", file_iterations, warmup: 50) do
  file_response.reset
  Saci::HTTPRange.send_file(file_request, file_response, large_path, large_body.size.to_i64)
  file_response.close
end

File.delete(small_path)
File.delete(large_path)
Dir.delete(dir)
