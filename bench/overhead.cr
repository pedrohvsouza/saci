ENV["APP_ENV"] = "test"
ENV["SECRET_KEY_BASE"] = "0123456789abcdef" * 4
ENV["SACI_LOG_SETUP"] = "0"

require "../src/saci"

QUICK = ARGV.includes?("--quick") || ENV["SACI_BENCH_QUICK"]? == "1"

class BenchNullLogBackend < ::Log::Backend
  def initialize
    super(::Log::DispatchMode::Direct)
  end

  def write(entry : ::Log::Entry) : Nil
  end
end

class OverheadController < Saci::Controller
  before_action only: [:filtered] do
    response.headers["X-Filter"] = "1"
  end

  def text
    render text: "ok"
  end

  def json
    render json: {id: 1, items: (1..20).map { |i| {n: i, label: "item #{i}"} }}
  end

  def headok
    head :ok
  end

  def untouched
    render text: "ok"
  end

  def write_session
    session["n"] = (session.int("n") || 0_i64) + 1
    render text: "ok"
  end

  def filtered
    render text: "ok"
  end
end

Saci.logger = ::Log.new("saci", BenchNullLogBackend.new, ::Log::Severity::Info)
Saci.log_requests = false

ROUTER = Saci::Router.new.draw do |r|
  r.get "/block" do |ctx, _|
    ctx.response.print "ok"
  end
  r.get "/text", OverheadController, :text
  r.get "/json", OverheadController, :json
  r.get "/head", OverheadController, :headok
  r.get "/session", OverheadController, :untouched
  r.get "/session_write", OverheadController, :write_session
  r.get "/filtered", OverheadController, :filtered
end

CONFIG = Saci::Configuration.new
CONFIG.public_file_server.enabled = false
CONFIG.assets.enabled = false

HANDLER = Saci::Handler.new(ROUTER, CONFIG)

class BenchSink < IO
  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
  end
end

def bench_context(response : HTTP::Server::Response, method : String, path : String) : HTTP::Server::Context
  response.reset
  request = HTTP::Request.new(method, path)
  HTTP::Server::Context.new(request, response)
end

SCENARIOS = [
  {"block route", "/block"},
  {"controller text", "/text"},
  {"controller json", "/json"},
  {"controller head", "/head"},
  {"controller session untouched", "/session"},
  {"controller session write", "/session_write"},
  {"controller before_action", "/filtered"},
]

def measure(scenario_name : String, path : String)
  response = HTTP::Server::Response.new(BenchSink.new)
  run = -> {
    ctx = bench_context(response, "GET", path)
    HANDLER.call(ctx)
    ctx.response.close
  }
  warmup = 100
  n = QUICK ? 500 : 1500
  warmup.times { run.call }

  GC.collect
  before = GC.stats.total_bytes
  n.times { run.call }
  bytes_per_op = (GC.stats.total_bytes - before).to_f / n

  best_ops = 0.0
  3.times do
    start = Time.instant
    n.times { run.call }
    elapsed = (Time.instant - start).total_seconds
    ops = n / elapsed
    best_ops = ops if ops > best_ops
  end

  puts "%s\tbytes/op=%.1f\tops/s=%.1f" % [scenario_name, bytes_per_op, best_ops]
end

SCENARIOS.each { |name, path| measure(name, path) }

subscription = Saci::Notifications.subscribe("process_action.saci") { |_event| nil }
begin
  measure("controller text subscribed", "/text")
ensure
  Saci::Notifications.unsubscribe(subscription)
end
