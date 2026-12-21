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

class BenchController < Saci::Controller
  protect_from_forgery only: [:submit]

  def static
    render text: "ok"
  end

  def show
    render text: "#{params["account_id"]}/#{params["item_id"]}"
  end

  def submit
    render text: "#{params["field0"]}|#{params["field9"]}"
  end

  def prefs
    visits = session.int("visits") || 0_i64
    session["visits"] = visits + 1
    token = cookies.signed[:token]
    cookies.signed[:token] = "token-#{visits}"
    render text: "#{token}:ok"
  end
end

Saci.logger = ::Log.new("saci", BenchNullLogBackend.new, ::Log::Severity::Info)
Saci.log_requests = true

ROUTER = Saci::Router.new.draw do |r|
  r.get "/static", BenchController, :static
  r.get "/accounts/:account_id/items/:item_id", BenchController, :show
  r.post "/submit", BenchController, :submit
  r.get "/prefs", BenchController, :prefs
end

CONFIG = Saci::Configuration.new
CONFIG.public_file_server.enabled = false
CONFIG.assets.enabled = false

HANDLER = Saci::Application.new(ROUTER, CONFIG).handler

CSRF_TOKEN     = "bench-csrf-token-0123456789abcdef"
FORM_FIELDS    = (0...10).map { |i| "field#{i}=value#{i}" }.join("&")
FORM_BODY      = "#{FORM_FIELDS}&authenticity_token=#{CSRF_TOKEN}"
SESSION_COOKIE = Saci::Secrets.sign(%({"visits":1}))
SIGNED_COOKIE  = Saci::Cookies.sign(Saci::Cookies.serialize("previous", :json))

class BenchSink < IO
  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
  end
end

def bench_context(response : HTTP::Server::Response, method : String, path : String, headers : HTTP::Headers? = nil, body : String? = nil) : HTTP::Server::Context
  response.reset
  request = HTTP::Request.new(method, path, headers || HTTP::Headers.new, body)
  HTTP::Server::Context.new(request, response)
end

SCENARIOS = [
  {"GET static", ->(response : HTTP::Server::Response) { bench_context(response, "GET", "/static") }},
  {"GET 2 path params", ->(response : HTTP::Server::Response) { bench_context(response, "GET", "/accounts/42/items/99") }},
  {"POST form 10 fields + CSRF", ->(response : HTTP::Server::Response) {
    bench_context(response, "POST", "/submit",
      HTTP::Headers{
        "Content-Type" => "application/x-www-form-urlencoded",
        "Cookie"       => "saci_csrf=#{CSRF_TOKEN}",
      }, FORM_BODY)
  }},
  {"GET session + signed cookie", ->(response : HTTP::Server::Response) {
    bench_context(response, "GET", "/prefs",
      HTTP::Headers{"Cookie" => "_saci_session=#{SESSION_COOKIE}; token=#{SIGNED_COOKIE}"})
  }},
  {"GET 404", ->(response : HTTP::Server::Response) { bench_context(response, "GET", "/missing/path") }},
]

def measure(scenario_name : String, builder : Proc(HTTP::Server::Response, HTTP::Server::Context))
  response = HTTP::Server::Response.new(BenchSink.new)
  run = ->(ctx : HTTP::Server::Context) {
    HANDLER.call(ctx)
    ctx.response.close
  }
  warmup = 100
  n = QUICK ? 500 : 1500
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

  puts "%s\tbytes/op=%.1f\tops/s=%.1f" % [scenario_name, bytes_per_op, best_ops]
end

SCENARIOS.each { |name, builder| measure(name, builder) }
