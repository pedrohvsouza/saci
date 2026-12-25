require "spec"
require "socket"
require "file_utils"
require "http/server"
require "openssl"
require "../src/saci"
require "../src/saci/fetch"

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

def with_http_fetch_server(handler : HTTP::Server::Context ->, &)
  server = HTTP::Server.new { |context| handler.call(context) }
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  begin
    yield "http://127.0.0.1:#{address.port}"
  ensure
    server.close rescue nil
  end
end

def run_openssl!(args : Array(String)) : Nil
  error = IO::Memory.new
  status = Process.run("openssl", args, output: IO::Memory.new, error: error)
  raise "openssl #{args.first} failed: #{error}" unless status.success?
end

def generate_tls_certs(dir : String) : {String, String, String}
  Dir.mkdir_p(dir)
  root_key = File.join(dir, "root.key")
  root_cert = File.join(dir, "root.pem")
  inter_key = File.join(dir, "intermediate.key")
  inter_csr = File.join(dir, "intermediate.csr")
  inter_cert = File.join(dir, "intermediate.pem")
  inter_ext = File.join(dir, "intermediate.ext")
  server_key = File.join(dir, "server.key")
  server_csr = File.join(dir, "server.csr")
  server_cert = File.join(dir, "server.pem")
  server_ext = File.join(dir, "server.ext")

  run_openssl!(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", root_key, "-out", root_cert,
                "-days", "2", "-subj", "/CN=Saci Fetch Test Root",
                "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign,cRLSign"])
  File.write(inter_ext, "basicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid,issuer\n")
  run_openssl!(["req", "-newkey", "rsa:2048", "-nodes", "-keyout", inter_key, "-out", inter_csr,
                "-subj", "/CN=Saci Fetch Test Intermediate"])
  run_openssl!(["x509", "-req", "-in", inter_csr, "-CA", root_cert, "-CAkey", root_key, "-CAcreateserial",
                "-out", inter_cert, "-days", "2", "-sha256", "-extfile", inter_ext])
  File.write(server_ext, "basicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:127.0.0.1,DNS:localhost\n")
  run_openssl!(["req", "-newkey", "rsa:2048", "-nodes", "-keyout", server_key, "-out", server_csr,
                "-subj", "/CN=127.0.0.1"])
  run_openssl!(["x509", "-req", "-in", server_csr, "-CA", inter_cert, "-CAkey", inter_key, "-CAcreateserial",
                "-out", server_cert, "-days", "2", "-sha256", "-extfile", server_ext])
  {inter_cert, server_cert, server_key}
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

  it "reads file:// URLs into memory and copies downloads atomically" do
    source = File.join(FETCH_TMP, "source.csv")
    content = "a,b\n1,2\n"
    File.write(source, content)
    url = "file://#{source}"

    expect_raises(Saci::Fetch::Error, /allow_file_urls/) { Saci::Fetch.get(url) }

    result = Saci::Fetch.get(url, allow_file_urls: true)
    result.status.should eq(200)
    result.url.should eq(url)
    result.body.should eq(content)
    result.path.should be_nil
    result.sha256.should eq(Digest::SHA256.hexdigest(content))
    result.bytes.should eq(content.bytesize)
    result.content_length.should eq(content.bytesize)
    result.etag.should be_nil
    result.last_modified.should be_nil
    result.attempts.should eq(1)
    result.not_modified?.should be_false

    target = File.join(FETCH_TMP, "copy.csv")
    copy = Saci::Fetch.download(url, to: target, allow_file_urls: true)
    copy.status.should eq(200)
    copy.path.should eq(target)
    copy.body.should be_nil
    copy.sha256.should eq(result.sha256)
    copy.bytes.should eq(content.bytesize)
    File.read(target).should eq(content)
    File.exists?("#{target}.part").should be_false

    big_target = File.join(FETCH_TMP, "too-big.csv")
    expect_raises(Saci::Fetch::TooLarge) { Saci::Fetch.download(url, to: big_target, max_bytes: 4, allow_file_urls: true) }
    File.exists?(big_target).should be_false
    File.exists?("#{big_target}.part").should be_false

    expect_raises(Saci::Fetch::Error, /GET file:/) do
      Saci::Fetch.get("file://#{File.join(FETCH_TMP, "missing.csv")}", allow_file_urls: true)
    end
  end

  it "pages with limit/offset, waiting between pages and retrying a failed page" do
    page_attempts = Hash(Int64, Int32).new(0)
    handler = FetchHandler.new do |req, io, _|
      query = URI::Params.parse(req.query || "")
      query["limit"]?.should eq("1000")
      offset = query["offset"]?.try(&.to_i64) || 0_i64
      page_attempts[offset] += 1
      if offset == 1000_i64 && page_attempts[offset] == 1
        fetch_reply(io, 503, "busy")
      else
        body = String.build do |str|
          str << %({"items":[)
          1000.times do |i|
            str << ',' if i > 0
            str << (offset + i)
          end
          str << %(],"hasMore":) << (offset + 1000 < 3000) << '}'
        end
        fetch_reply(io, 200, body)
      end
    end
    with_fetch_server(handler) do |server|
      pages = [] of Int32
      started = Time.instant
      Saci::Fetch.get_paginated(server.url("/items"), {"q" => "a"}, limit: 1000,
        delay: 30.milliseconds, base_delay: 1.millisecond) do |page|
        page.items.size.should eq(1000)
        page.has_more?.should eq(pages.size < 2)
        pages << page.items.size
      end
      elapsed = Time.instant - started
      pages.size.should eq(3)
      elapsed.should be >= 60.milliseconds
      server.requests.size.should eq(4)
      first_query = URI::Params.parse(server.requests.first.query || "")
      first_query["q"]?.should eq("a")
      first_query["limit"]?.should eq("1000")
      first_query["offset"]?.should eq("0")
    end
  end

  it "follows next links and stops on empty items or a missing next link" do
    handler = FetchHandler.new do |req, io, _|
      case req.path
      when "/link"
        fetch_reply(io, 200, %({"items":[1,2],"next":"/link2"}))
      when "/link2"
        fetch_reply(io, 200, %({"items":[3]}))
      when "/empty"
        fetch_reply(io, 200, %({"items":[],"hasMore":true}))
      else
        fetch_reply(io, 404, "")
      end
    end
    with_fetch_server(handler) do |server|
      bodies = [] of String
      Saci::Fetch.get_paginated(server.url("/link"), nil, limit: 2, delay: Time::Span.zero) do |page|
        bodies << page.body.not_nil!
      end
      bodies.size.should eq(2)
      server.requests.map(&.path).should eq(["/link", "/link2"])
      collected = Saci::Fetch.get_paginated(server.url("/link"), nil, limit: 2, delay: Time::Span.zero)
      collected.size.should eq(2)
      collected.first.items.size.should eq(2)
      Saci::Fetch::Client.new.get_paginated(server.url("/link"), nil, limit: 2, delay: Time::Span.zero).size.should eq(2)

      empty_pages = 0
      Saci::Fetch.get_paginated(server.url("/empty"), nil, limit: 10, delay: Time::Span.zero) do |_page|
        empty_pages += 1
      end
      empty_pages.should eq(1)
    end
  end

  it "spaces requests per host with min_interval" do
    handler = FetchHandler.new { |_, io, _| fetch_reply(io, 200, "ok") }
    other_handler = FetchHandler.new { |_, io, _| fetch_reply(io, 200, "other") }
    with_fetch_server(handler) do |server|
      with_fetch_server(other_handler) do |other|
        client = Saci::Fetch::Client.new(min_interval: 200.milliseconds)
        started = Time.instant
        5.times { client.get(server.url("/")).body.should eq("ok") }
        (Time.instant - started).should be >= 800.milliseconds

        other_started = Time.instant
        client.get(other.url("/")).body.should eq("other")
        (Time.instant - other_started).should be < 150.milliseconds

        aliased = Saci::Fetch::Client.new(throttle: 10.milliseconds)
        aliased.min_interval.should eq(10.milliseconds)
      end
    end

    retry_sleeps = [] of Time::Span
    flaky = FetchHandler.new do |_, io, count|
      count == 1 ? fetch_reply(io, 503, "busy") : fetch_reply(io, 200, "ok")
    end
    with_fetch_server(flaky) do |server|
      client = fetch_client(retry_sleeps, retries: 1, min_interval: 200.milliseconds, base_delay: 1.millisecond)
      client.get(server.url("/")).body.should eq("ok")
      retry_sleeps.any? { |span| span >= 150.milliseconds }.should be_true
    end
  end

  it "serves fresh FileCache entries and stays offline, revalidating after ttl" do
    hits = 0
    handler = FetchHandler.new do |req, io, _|
      hits += 1
      if req.headers["If-None-Match"]? == %("v1")
        fetch_reply(io, 304, "")
      else
        fetch_reply(io, 200, "cached payload", {"ETag" => %("v1")})
      end
    end
    with_fetch_server(handler) do |server|
      dir = File.join(FETCH_TMP, "ttl-cache")
      cache = Saci::Fetch::FileCache.new(dir, ttl: 5.seconds)
      client = Saci::Fetch::Client.new(cache: cache)
      first = client.get(server.url("/data"))
      first.body.should eq("cached payload")
      hits.should eq(1)

      second = client.get(server.url("/data"))
      second.body.should eq("cached payload")
      second.not_modified?.should be_false
      second.etag.should eq(%("v1"))
      hits.should eq(1)

      offline_cache = Saci::Fetch::FileCache.new(dir, ttl: 5.seconds, offline: true)
      offline = Saci::Fetch::Client.new(cache: offline_cache)
      offline.get(server.url("/data")).body.should eq("cached payload")
      hits.should eq(1)

      client_offline = Saci::Fetch::Client.new(cache: cache, offline: true)
      client_offline.get(server.url("/data")).body.should eq("cached payload")
      hits.should eq(1)

      empty_dir = File.join(FETCH_TMP, "offline-empty")
      missing = Saci::Fetch::Client.new(cache: Saci::Fetch::FileCache.new(empty_dir, offline: true))
      expect_raises(Saci::Fetch::Error, /offline cache miss/) { missing.get(server.url("/missing")) }

      stale_cache = Saci::Fetch::FileCache.new(dir, ttl: 1.millisecond)
      sleep 5.milliseconds
      stale_client = Saci::Fetch::Client.new(cache: stale_cache)
      third = stale_client.get(server.url("/data"))
      third.not_modified?.should be_true
      third.body.should eq("cached payload")
      hits.should eq(2)
      server.requests.last.headers["If-None-Match"]?.should eq(%("v1"))
    end
  end

  it "sends HEAD requests with the same retries and redirects" do
    requests = [] of String
    handler = ->(ctx : HTTP::Server::Context) do
      requests << "#{ctx.request.method} #{ctx.request.path}"
      case ctx.request.path
      when "/start"
        ctx.response.status_code = 302
        ctx.response.headers["Location"] = "/retry"
      when "/retry"
        if requests.count { |r| r == "HEAD /retry" } == 1
          ctx.response.status_code = 503
          ctx.response.headers["Retry-After"] = "2"
        else
          ctx.response.headers["ETag"] = %("h1")
          ctx.response.headers["Last-Modified"] = "Wed, 09 Dec 2026 10:00:00 GMT"
          ctx.response.headers["Content-Length"] = "12345"
        end
      when "/loop"
        ctx.response.status_code = 307
        ctx.response.headers["Location"] = "/loop"
      else
        ctx.response.status_code = 404
      end
    end
    with_http_fetch_server(handler) do |base|
      sleeps = [] of Time::Span
      result = fetch_client(sleeps).head(base + "/start")
      result.status.should eq(200)
      result.etag.should eq(%("h1"))
      result.last_modified.should eq("Wed, 09 Dec 2026 10:00:00 GMT")
      result.content_length.should eq(12345)
      result.url.should eq(base + "/retry")
      result.body.should be_nil
      result.bytes.should eq(0)
      result.attempts.should eq(2)
      result.redirects.should eq([base + "/retry"])
      requests.should eq(["HEAD /start", "HEAD /retry", "HEAD /start", "HEAD /retry"])
      sleeps.should eq([2.seconds])

      expect_raises(Saci::Fetch::TooManyRedirects) { fetch_client(max_redirects: 2).head(base + "/loop") }
    end
  end

  it "sends explicit validators to a missing destination and leaves it untouched on 304" do
    last_modified = "Wed, 09 Dec 2026 10:00:00 GMT"
    seen = [] of HTTP::Headers
    handler = ->(ctx : HTTP::Server::Context) do
      seen << ctx.request.headers.dup
      if ctx.request.headers["If-None-Match"]? == %("v1") &&
         ctx.request.headers["If-Modified-Since"]? == last_modified
        ctx.response.status_code = 304
      else
        ctx.response.print "fresh"
      end
    end
    with_http_fetch_server(handler) do |base|
      target = File.join(FETCH_TMP, "release.csv")
      result = Saci::Fetch.download(base + "/release.csv", to: target,
        etag: %("v1"), last_modified: last_modified)
      seen.last["If-None-Match"].should eq(%("v1"))
      seen.last["If-Modified-Since"].should eq(last_modified)
      result.not_modified?.should be_true
      result.status.should eq(304)
      result.path.should be_nil
      result.etag.should eq(%("v1"))
      result.last_modified.should eq(last_modified)
      File.exists?(target).should be_false
      File.exists?("#{target}.part").should be_false

      File.write(target, "old copy")
      existing = Saci::Fetch.download(base + "/release.csv", to: target,
        etag: %("v1"), last_modified: last_modified)
      existing.not_modified?.should be_true
      existing.path.should eq(target)
      existing.sha256.should eq(Digest::SHA256.hexdigest("old copy"))
      File.read(target).should eq("old copy")

      fresh_target = File.join(FETCH_TMP, "fresh.csv")
      fresh = Saci::Fetch.download(base + "/release.csv", to: fresh_target, etag: %("v1"))
      fresh.not_modified?.should be_false
      File.read(fresh_target).should eq("fresh")
    end
  end

  it "requests with form, body and cookies shared across calls" do
    seen = [] of {String, String, HTTP::Headers, String}
    handler = ->(ctx : HTTP::Server::Context) do
      body = ctx.request.body.try(&.gets_to_end) || ""
      seen << {ctx.request.method, ctx.request.path, ctx.request.headers.dup, body}
      case ctx.request.path
      when "/login"
        ctx.response.headers.add("Set-Cookie", "sid=abc; Path=/; HttpOnly")
        ctx.response.print "logged in"
      when "/submit"
        if ctx.request.headers["Cookie"]? == "sid=abc"
          ctx.response.print "ok #{body}"
        else
          ctx.response.status_code = 401
          ctx.response.print "no cookie"
        end
      when "/raw"
        ctx.response.print "#{ctx.request.method} #{ctx.request.headers["Content-Type"]?} #{body}"
      when "/redirect"
        ctx.response.status_code = 303
        ctx.response.headers["Location"] = "/submit"
      when "/retry"
        if seen.count { |r| r[0] == "POST" && r[1] == "/retry" } == 1
          ctx.response.status_code = 502
          ctx.response.print "busy"
        else
          ctx.response.print "retried"
        end
      else
        ctx.response.status_code = 404
      end
    end
    with_http_fetch_server(handler) do |base|
      jar = HTTP::Cookies.new
      login = Saci::Fetch.request("GET", base + "/login", cookies: jar)
      login.body.should eq("logged in")
      jar["sid"]?.not_nil!.value.should eq("abc")

      submit = Saci::Fetch.request(:post, base + "/submit", form: {"name" => "Ada"}, cookies: jar)
      submit.status.should eq(200)
      submit.body.should eq("ok name=Ada")
      seen.last[2]["Content-Type"]?.should eq("application/x-www-form-urlencoded")
      seen.last[2]["Cookie"]?.should eq("sid=abc")

      raw = Saci::Fetch.request("PUT", base + "/raw", body: "payload",
        headers: HTTP::Headers{"Content-Type" => "text/plain"})
      raw.body.should eq("PUT text/plain payload")
      raw.sha256.should eq(Digest::SHA256.hexdigest("PUT text/plain payload"))

      redirected = Saci::Fetch.request("POST", base + "/redirect", form: {"a" => "1"}, cookies: jar)
      redirected.status.should eq(200)
      redirected.body.should eq("ok ")
      seen.last[0].should eq("GET")
      seen.last[2]["Cookie"]?.should eq("sid=abc")

      sleeps = [] of Time::Span
      retried = fetch_client(sleeps).request("POST", base + "/retry", form: {"x" => "1"})
      retried.body.should eq("retried")
      retried.attempts.should eq(2)
      sleeps.size.should eq(1)
    end
  end

  it "verifies TLS servers with tls: and ca_file:" do
    pending!("openssl CLI is not available") unless Process.find_executable("openssl")
    cert_dir = File.join(FETCH_TMP, "tls")
    intermediate, server_cert, server_key = generate_tls_certs(cert_dir)
    context = OpenSSL::SSL::Context::Server.new
    context.certificate_chain = server_cert
    context.private_key = server_key
    seen = [] of String
    server = HTTP::Server.new do |ctx|
      seen << "#{ctx.request.method} #{ctx.request.path}"
      ctx.response.print(ctx.request.path == "/download" ? FETCH_DATA : "secure")
    end
    address = server.bind_tls("127.0.0.1", 0, context)
    spawn { server.listen }
    begin
      base = "https://127.0.0.1:#{address.port}"
      default_client = Saci::Fetch::Client.new(retries: 0)
      error = expect_raises(Saci::Fetch::NetworkError) { default_client.get(base + "/") }
      error.cause.should_not be_nil

      ok = Saci::Fetch.get(base + "/", ca_file: intermediate)
      ok.status.should eq(200)
      ok.body.should eq("secure")

      client_context = OpenSSL::SSL::Context::Client.new
      client_context.ca_certificates = intermediate
      client_context.add_x509_verify_flags(OpenSSL::SSL::X509VerifyFlags::PARTIAL_CHAIN)
      via_tls = Saci::Fetch.get(base + "/", tls: client_context)
      via_tls.body.should eq("secure")

      target = File.join(FETCH_TMP, "tls-download.csv")
      download = Saci::Fetch.download(base + "/download", to: target, ca_file: intermediate)
      download.sha256.should eq(FETCH_SHA)
      File.read(target).should eq(FETCH_DATA)

      head = Saci::Fetch.head(base + "/", ca_file: intermediate)
      head.status.should eq(200)
      head.content_length.should eq(6)

      jar = HTTP::Cookies.new
      post = Saci::Fetch.request("POST", base + "/", form: {"a" => "1"}, ca_file: intermediate, cookies: jar)
      post.body.should eq("secure")
      seen.should contain("HEAD /")
      seen.should contain("POST /")
    ensure
      server.close rescue nil
    end
  end
end
