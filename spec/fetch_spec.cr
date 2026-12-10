require "spec"
require "socket"
require "file_utils"
require "../src/saci"

alias FetchHandler = Proc(HTTP::Request, IO, Int32, Nil)

class FetchTestServer
  getter port : Int32
  getter requests = [] of HTTP::Request

  def initialize(@handler : FetchHandler)
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn do
      while socket = @server.accept?
        spawn serve(socket)
      end
    end
  end

  def url(path : String) : String
    "http://127.0.0.1:#{@port}#{path}"
  end

  def close : Nil
    @server.close
  end

  private def serve(socket : TCPSocket) : Nil
    request = HTTP::Request.from_io(socket)
    if request.is_a?(HTTP::Request)
      @requests << request
      @handler.call(request, socket, @requests.size)
    end
  rescue IO::Error
  ensure
    socket.close rescue nil
  end
end

def fetch_reply(io : IO, status : Int32, body : String = "", headers : Hash(String, String) = {} of String => String,
                send_bytes : Int32? = nil) : Nil
  io << "HTTP/1.1 " << status << " " << (HTTP::Status.from_value?(status).try(&.description) || "Status") << "\r\n"
  headers.each { |key, value| io << key << ": " << value << "\r\n" }
  io << "Content-Length: " << body.bytesize << "\r\n" unless headers.has_key?("Transfer-Encoding")
  io << "Connection: close\r\n\r\n"
  bytes = body.to_slice
  io.write(send_bytes ? bytes[0, send_bytes] : bytes)
  io.flush
end

def with_fetch_server(handler : FetchHandler, &)
  server = FetchTestServer.new(handler)
  begin
    yield server
  ensure
    server.close
  end
end

def fetch_client(sleeps : Array(Time::Span)? = nil, **options) : Saci::Fetch::Client
  client = Saci::Fetch::Client.new(**options)
  client.sleeper = ->(span : Time::Span) { sleeps.try(&.<<(span)); nil }
  client
end

FETCH_TMP  = File.join(Dir.tempdir, "saci_fetch_spec_#{Process.pid}")
FETCH_DATA = String.build { |io| 20_000.times { |i| io << "row " << i << "\n" } }
FETCH_SHA  = Digest::SHA256.hexdigest(FETCH_DATA)

def fetch_file_handler(etag : String, truncate_first : Int32? = nil) : FetchHandler
  ->(req : HTTP::Request, io : IO, count : Int32) do
    range = req.headers["Range"]?
    if range && req.headers["If-Range"]? == etag && (m = range.match(/bytes=(\d+)-/))
      start = m[1].to_i
      if start >= FETCH_DATA.bytesize
        fetch_reply(io, 416, "", {"Content-Range" => "bytes */#{FETCH_DATA.bytesize}"})
      else
        fetch_reply(io, 206, FETCH_DATA.byte_slice(start),
          {"ETag" => etag, "Content-Range" => "bytes #{start}-#{FETCH_DATA.bytesize - 1}/#{FETCH_DATA.bytesize}"})
      end
    elsif req.headers["If-None-Match"]? == etag
      fetch_reply(io, 304, "", {"ETag" => etag})
    elsif count == 1 && truncate_first
      fetch_reply(io, 200, FETCH_DATA, {"ETag" => etag, "Accept-Ranges" => "bytes"}, send_bytes: truncate_first)
    else
      fetch_reply(io, 200, FETCH_DATA, {"ETag" => etag, "Accept-Ranges" => "bytes"})
    end
    nil
  end
end

describe Saci::Fetch do
  before_each do
    FileUtils.rm_rf(FETCH_TMP)
    Dir.mkdir_p(FETCH_TMP)
  end

  after_each { FileUtils.rm_rf(FETCH_TMP) }

  it "fetches a body with status, headers, sha256, size and time" do
    handler = FetchHandler.new do |req, io, _|
      fetch_reply(io, 200, "hello #{req.path}", {"ETag" => %("v1"), "Last-Modified" => "Wed, 09 Dec 2026 10:00:00 GMT"})
    end
    with_fetch_server(handler) do |server|
      before = Time.utc
      result = Saci::Fetch.get(server.url("/a?x=1"))
      result.status.should eq(200)
      result.body.should eq("hello /a")
      result.path.should be_nil
      result.sha256.should eq(Digest::SHA256.hexdigest("hello /a"))
      result.bytes.should eq(8)
      result.etag.should eq(%("v1"))
      result.last_modified.should eq("Wed, 09 Dec 2026 10:00:00 GMT")
      result.headers["ETag"].should eq(%("v1"))
      result.fetched_at.should be >= before
      result.attempts.should eq(1)
      result.not_modified?.should be_false
      server.requests.first.resource.should eq("/a?x=1")
      server.requests.first.headers["User-Agent"].should start_with("Saci::Fetch/")
    end
  end

  it "retries 5xx with exponential backoff and jitter" do
    handler = FetchHandler.new do |_, io, count|
      count < 3 ? fetch_reply(io, 503, "busy") : fetch_reply(io, 200, "ok")
    end
    with_fetch_server(handler) do |server|
      sleeps = [] of Time::Span
      result = fetch_client(sleeps, base_delay: 100.milliseconds).get(server.url("/"))
      result.body.should eq("ok")
      result.attempts.should eq(3)
      sleeps.size.should eq(2)
      sleeps[0].should be >= 50.milliseconds
      sleeps[0].should be <= 100.milliseconds
      sleeps[1].should be >= 100.milliseconds
      sleeps[1].should be <= 200.milliseconds
    end
    client = Saci::Fetch::Client.new(base_delay: 1.second, max_delay: 4.seconds)
    10.times { client.backoff(10).should be <= 4.seconds }
  end

  it "honors Retry-After on 429 and 503" do
    date = HTTP.format_time(Time.utc + 30.seconds)
    handler = FetchHandler.new do |_, io, count|
      case count
      when 1 then fetch_reply(io, 429, "slow down", {"Retry-After" => "7"})
      when 2 then fetch_reply(io, 503, "later", {"Retry-After" => date})
      else        fetch_reply(io, 200, "done")
      end
    end
    with_fetch_server(handler) do |server|
      sleeps = [] of Time::Span
      fetch_client(sleeps).get(server.url("/")).body.should eq("done")
      sleeps[0].should eq(7.seconds)
      sleeps[1].should be > 25.seconds
      sleeps[1].should be <= 30.seconds
    end
    fetch_client(max_retry_after: 1.minute).retry_after(HTTP::Headers{"Retry-After" => "86400"}).should eq(1.minute)
  end

  it "raises HTTPError after the last retry, or returns the result when asked" do
    handler = FetchHandler.new { |_, io, _| fetch_reply(io, 502, "bad gateway") }
    with_fetch_server(handler) do |server|
      error = expect_raises(Saci::Fetch::HTTPError) { fetch_client(retries: 2).get(server.url("/")) }
      error.status.should eq(502)
      error.result.attempts.should eq(3)
      server.requests.size.should eq(3)
      result = fetch_client(retries: 0, raise_on_error: false).get(server.url("/"))
      result.status.should eq(502)
      result.body.should eq("bad gateway")
      result.success?.should be_false
    end
  end

  it "does not retry other client errors" do
    handler = FetchHandler.new { |_, io, _| fetch_reply(io, 404, "missing") }
    with_fetch_server(handler) do |server|
      expect_raises(Saci::Fetch::HTTPError, /HTTP 404/) { fetch_client.get(server.url("/")) }
      server.requests.size.should eq(1)
    end
  end

  it "retries network errors and truncated bodies" do
    handler = FetchHandler.new do |_, io, count|
      count == 1 ? fetch_reply(io, 200, FETCH_DATA, send_bytes: 1000) : fetch_reply(io, 200, FETCH_DATA)
    end
    with_fetch_server(handler) do |server|
      result = fetch_client.get(server.url("/"))
      result.attempts.should eq(2)
      result.sha256.should eq(FETCH_SHA)
      result.bytes.should eq(FETCH_DATA.bytesize)
    end

    closed = TCPServer.new("127.0.0.1", 0)
    port = closed.local_address.port
    closed.close
    sleeps = [] of Time::Span
    error = expect_raises(Saci::Fetch::NetworkError, /after 3 attempt/) do
      fetch_client(sleeps, retries: 2).get("http://127.0.0.1:#{port}/")
    end
    error.cause.should be_a(IO::Error)
    sleeps.size.should eq(2)
  end

  it "times out slow responses" do
    handler = FetchHandler.new do |_, io, _|
      sleep 400.milliseconds
      fetch_reply(io, 200, "late")
    end
    with_fetch_server(handler) do |server|
      error = expect_raises(Saci::Fetch::NetworkError) do
        fetch_client(retries: 0, read_timeout: 50.milliseconds).get(server.url("/"))
      end
      error.cause.should be_a(IO::TimeoutError)
    end
  end

  it "follows redirects up to the limit" do
    handler = FetchHandler.new do |req, io, _|
      case req.path
      when "/start"  then fetch_reply(io, 301, "", {"Location" => "/middle"})
      when "/middle" then fetch_reply(io, 302, "", {"Location" => "end?k=v"})
      when "/end"    then fetch_reply(io, 200, "arrived #{req.query}")
      else                fetch_reply(io, 307, "", {"Location" => "/loop"})
      end
    end
    with_fetch_server(handler) do |server|
      result = fetch_client.get(server.url("/start"))
      result.body.should eq("arrived k=v")
      result.url.should eq(server.url("/end?k=v"))
      result.redirects.should eq([server.url("/middle"), server.url("/end?k=v")])
      expect_raises(Saci::Fetch::TooManyRedirects) { fetch_client(max_redirects: 3).get(server.url("/loop")) }
      server.requests.count { |r| r.path == "/loop" }.should eq(4)
    end
  end

  it "drops credentials when a redirect leaves the origin" do
    other = FetchTestServer.new(FetchHandler.new { |_, io, _| fetch_reply(io, 200, "elsewhere") })
    handler = FetchHandler.new do |req, io, _|
      case req.path
      when "/same" then fetch_reply(io, 302, "", {"Location" => "/final"})
      when "/away" then fetch_reply(io, 302, "", {"Location" => other.url("/x")})
      when "/file" then fetch_reply(io, 302, "", {"Location" => "file:///etc/passwd"})
      else              fetch_reply(io, 200, "home")
      end
    end
    begin
      with_fetch_server(handler) do |server|
        auth = HTTP::Headers{"Authorization" => "Bearer secret"}
        fetch_client.get(server.url("/same"), auth)
        server.requests.last.headers["Authorization"]?.should eq("Bearer secret")
        fetch_client.get(server.url("/away"), auth).body.should eq("elsewhere")
        other.requests.last.headers["Authorization"]?.should be_nil
        expect_raises(Saci::Fetch::Error, /unsupported URL/) { fetch_client.get(server.url("/file")) }
      end
    ensure
      other.close
    end
  end

  it "sends conditional requests and returns the cached copy on 304" do
    handler = FetchHandler.new do |req, io, _|
      if req.headers["If-None-Match"]? == %("v1") || req.headers["If-Modified-Since"]? == "Tue, 08 Dec 2026 00:00:00 GMT"
        fetch_reply(io, 304, "")
      else
        fetch_reply(io, 200, "payload", {"ETag" => %("v1")})
      end
    end
    with_fetch_server(handler) do |server|
      cache = Saci::Fetch::MemoryCache.new
      client = fetch_client(cache: cache)
      first = client.get(server.url("/data"))
      first.not_modified?.should be_false
      second = client.get(server.url("/data"))
      server.requests.last.headers["If-None-Match"].should eq(%("v1"))
      second.not_modified?.should be_true
      second.status.should eq(304)
      second.body.should eq("payload")
      second.sha256.should eq(first.sha256)
      second.etag.should eq(%("v1"))

      bare = Saci::Fetch.get(server.url("/data"), etag: %("v1"))
      bare.not_modified?.should be_true
      bare.body.should be_nil
      bare.success?.should be_true
      Saci::Fetch.get(server.url("/data"), last_modified: "Tue, 08 Dec 2026 00:00:00 GMT").not_modified?.should be_true

      file_cache = Saci::Fetch::FileCache.new(File.join(FETCH_TMP, "cache"))
      fetch_client(cache: file_cache).get(server.url("/data"))
      again = fetch_client(cache: Saci::Fetch::FileCache.new(File.join(FETCH_TMP, "cache"))).get(server.url("/data"))
      again.not_modified?.should be_true
      again.body.should eq("payload")
    end
  end

  it "streams a download to a file and skips it when unchanged" do
    with_fetch_server(fetch_file_handler(%("f1"))) do |server|
      target = File.join(FETCH_TMP, "data.csv")
      cache = Saci::Fetch::MemoryCache.new
      result = Saci::Fetch.download(server.url("/data.csv"), to: target, cache: cache)
      result.path.should eq(target)
      result.body.should be_nil
      result.sha256.should eq(FETCH_SHA)
      result.bytes.should eq(FETCH_DATA.bytesize)
      File.read(target).should eq(FETCH_DATA)
      File.exists?("#{target}.part").should be_false

      again = Saci::Fetch.download(server.url("/data.csv"), to: target, cache: cache)
      again.not_modified?.should be_true
      again.path.should eq(target)
      again.sha256.should eq(FETCH_SHA)

      File.delete(target)
      fresh = Saci::Fetch.download(server.url("/data.csv"), to: target, cache: cache)
      fresh.not_modified?.should be_false
      server.requests.last.headers["If-None-Match"]?.should be_nil
    end
  end

  it "resumes an interrupted download with Range and If-Range" do
    with_fetch_server(fetch_file_handler(%("f1"), truncate_first: 70_000)) do |server|
      target = File.join(FETCH_TMP, "data.csv")
      result = fetch_client.get(server.url("/data.csv"), to: target)
      result.resumed?.should be_true
      result.attempts.should eq(2)
      result.sha256.should eq(FETCH_SHA)
      result.bytes.should eq(FETCH_DATA.bytesize)
      File.read(target).should eq(FETCH_DATA)
      second = server.requests[1]
      second.headers["Range"].should eq("bytes=70000-")
      second.headers["If-Range"].should eq(%("f1"))
      File.exists?("#{target}.part").should be_false
    end
  end

  it "resumes in a later call and restarts when the file changed" do
    target = File.join(FETCH_TMP, "data.csv")
    with_fetch_server(fetch_file_handler(%("f1"), truncate_first: 50_000)) do |server|
      expect_raises(Saci::Fetch::NetworkError) { fetch_client(retries: 0).get(server.url("/x"), to: target) }
      File.size("#{target}.part").should eq(50_000)
    end
    with_fetch_server(fetch_file_handler(%("f2"))) do |server|
      result = fetch_client(retries: 0).get(server.url("/x"), to: target)
      server.requests.first.headers["If-Range"].should eq(%("f1"))
      result.resumed?.should be_false
      result.sha256.should eq(FETCH_SHA)
      File.read(target).should eq(FETCH_DATA)
    end
  end

  it "starts over when the server answers 416" do
    target = File.join(FETCH_TMP, "data.csv")
    File.write("#{target}.part", FETCH_DATA + "extra")
    File.write("#{target}.part.validator", %("f1"))
    with_fetch_server(fetch_file_handler(%("f1"))) do |server|
      result = fetch_client(retries: 0).get(server.url("/x"), to: target)
      server.requests.map(&.headers["Range"]?).should eq(["bytes=#{FETCH_DATA.bytesize + 5}-", nil])
      result.sha256.should eq(FETCH_SHA)
      File.read(target).should eq(FETCH_DATA)
    end
  end

  it "enforces the size limit from Content-Length and while streaming" do
    target = File.join(FETCH_TMP, "big.csv")
    with_fetch_server(fetch_file_handler(%("f1"))) do |server|
      expect_raises(Saci::Fetch::TooLarge) { fetch_client(max_bytes: 1000).get(server.url("/big"), to: target) }
      File.exists?(target).should be_false
      File.exists?("#{target}.part").should be_false
      server.requests.size.should eq(1)
    end
    chunked = FetchHandler.new do |_, io, _|
      io << "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
      5.times { io << "3e8\r\n" << ("x" * 1000) << "\r\n" }
      io << "0\r\n\r\n"
      io.flush
    end
    with_fetch_server(chunked) do |server|
      expect_raises(Saci::Fetch::TooLarge) { fetch_client(max_bytes: 2500).get(server.url("/")) }
      fetch_client(max_bytes: 5000).get(server.url("/")).bytes.should eq(5000)
    end
  end
end
