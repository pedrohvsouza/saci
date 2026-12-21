require "json"
require "socket"
require "../src/saci"
require "../src/saci/job"

QUICK = ARGV.includes?("--quick") || ENV["SACI_BENCH_QUICK"]? == "1"

# In-process allocation/speed benchmark for the misc area:
#   Cache (memory store), Job (inline/async), Cable fan-out, Mailer, Fetch.
# Reports bytes allocated per operation and ops/s after a warm-up.

private def measure(label : String, n : Int32, warmup : Int32? = nil, &)
  iterations = QUICK ? [n // 2, 1].max : n
  warming = warmup || iterations
  warming.times { yield }
  GC.collect
  before = GC.stats.total_bytes
  t0 = Time.instant
  iterations.times { yield }
  elapsed = Time.instant - t0
  allocated = GC.stats.total_bytes - before
  bytes = allocated.to_f64 / iterations
  ops = iterations.to_f64 / elapsed.total_seconds
  puts "%s\tbytes/op=%.1f\tops/s=%.1f" % [label, bytes, ops]
end

# -- Cache -------------------------------------------------------------------

private def bench_cache
  Saci::Cache.reset!
  Saci::Cache.write("hit", "cached-value")
  measure("cache.read.hit", 200_000) { Saci::Cache.read("hit") }
  measure("cache.read.miss", 200_000) { Saci::Cache.read("missing") }
  measure("cache.write", 200_000) { Saci::Cache.write("write-key", "value") }
  measure("cache.fetch.hit", 100_000) { Saci::Cache.fetch("hit") { "computed" } }
  measure("cache.fetch.miss", 100_000) { Saci::Cache.fetch("miss") { "computed" } }
  Saci::Cache.reset!
end

# -- Jobs --------------------------------------------------------------------

class BenchJob < Saci::Job::Base
  def perform(payload : JSON::Any) : Nil
  end
end

BENCH_ASYNC_DONE = ::Channel(Nil).new(1)

class BenchAsyncJob < Saci::Job::Base
  def perform(payload : JSON::Any) : Nil
    BENCH_ASYNC_DONE.send(nil)
  end
end

private def bench_job
  payload = {"id" => 42, "name" => "bench", "enabled" => true}
  Saci::Job.queue_adapter = :inline
  measure("job.inline", 20_000) { BenchJob.perform_later(payload) }
  Saci::Job.queue_adapter = :async
  measure("job.async", 2_000) do
    BenchAsyncJob.perform_later(payload)
    BENCH_ASYNC_DONE.receive
  end
  Saci::Job.queue_adapter = :async
end

# -- Cable -------------------------------------------------------------------

class BenchSink < IO
  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
  end
end

private def bench_cable
  # No writer fibers: avoid timing-dependent drain allocations in the measured fan-out.
  Saci::Cable.writer_pool_size = 0
  server = Saci::Cable::Server.new
  identifier = Saci::Cable.identifier_for("BenchChannel")
  params = {} of String => JSON::Any
  100.times do
    connection = Saci::Cable::Connection.new(
      HTTP::WebSocket.new(BenchSink.new), Saci::Params.new, server,
      message_buffer_size: 1_000_000)
    channel = Saci::Cable::Channel.new(connection, identifier, params)
    server.add_stream(connection, "bench:room", identifier, channel)
  end
  payload = {"event" => "ping", "seq" => 42_i64}
  # 6000 warm-up broadcasts grow each connection deque to its 8192-slot
  # capacity; the measured 1000 broadcasts then reuse it.
  measure("cable.broadcast100", 1_000, warmup: 6_000) do
    server.broadcast("bench:room", payload)
  end
end

# -- Mailer ------------------------------------------------------------------

class BenchMailer < Saci::Mailer::Base
  default_from "noreply@example.com"
  before_action :add_header
  after_action :after_mail

  def self.add_header : Nil
    headers["X-Bench"] = "1"
  end

  def self.after_mail : Nil
  end

  def self.welcome(email : String) : Saci::Mailer::Mail
    mail(to: email, subject: "Welcome!") do |format|
      format.text { "Welcome, #{email}!" }
      format.html { "<h1>Welcome, #{email}!</h1>" }
    end
  end
end

class BenchPlainMailer < Saci::Mailer::Base
  default_from "noreply@example.com"

  def self.welcome(email : String) : Saci::Mailer::Mail
    mail(to: email, subject: "Welcome!") do |format|
      format.text { "Welcome, #{email}!" }
      format.html { "<h1>Welcome, #{email}!</h1>" }
    end
  end
end

private def bench_mail
  measure("mail.build_render", 20_000) do
    BenchMailer.welcome("a@b.c").to_mime
  end
  measure("mail.plain_build_render", 20_000) do
    BenchPlainMailer.welcome("a@b.c").to_mime
  end
end

# -- Fetch -------------------------------------------------------------------

class BenchHttpServer
  getter port : Int32

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.as(Socket::IPAddress).port
    @response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello world".to_slice
    spawn { run }
  end

  private def run : Nil
    buf = Bytes.new(8192)
    loop do
      socket = @server.accept?
      break unless socket
      begin
        total = 0
        found = false
        while total < buf.size
          n = socket.read(buf[total, buf.size - total])
          break if n == 0
          total += n
          i = 0
          while i + 3 < total
            if buf[i] == 13_u8 && buf[i + 1] == 10_u8 && buf[i + 2] == 13_u8 && buf[i + 3] == 10_u8
              found = true
              break
            end
            i += 1
          end
          break if found
        end
        socket.write(@response)
        socket.flush
      rescue IO::Error
      ensure
        socket.close rescue nil
      end
    end
  rescue
  end
end

private def bench_fetch
  http = BenchHttpServer.new
  url = "http://127.0.0.1:#{http.port}/data.txt"
  measure("fetch.get", 1_000) { Saci::Fetch.get(url) }
end

bench_cache
bench_job
bench_cable
bench_mail
bench_fetch
