require "spec"
require "../src/saci"

private def fold_byte(byte : UInt8) : UInt8
  char = byte.unsafe_chr
  return byte + 32 if char.ascii_uppercase?
  return '-'.ord.to_u8 if char == '_'
  byte
end

describe HTTP::Headers::Key do
  it "folds every byte in every position as the comparison does" do
    256.times do |value|
      byte = value.to_u8
      8.times do |position|
        shift = position * 8
        HTTP::Headers::Key.fold(byte.to_u64 << shift).should eq(fold_byte(0_u8).to_u64 | (fold_byte(byte).to_u64 << shift))
        ones = UInt64::MAX ^ ((byte ^ 0xff_u8).to_u64 << shift)
        HTTP::Headers::Key.fold(ones).should eq(UInt64::MAX ^ ((fold_byte(byte) ^ 0xff_u8).to_u64 << shift))
      end
    end
  end

  it "finds headers whatever their case, length or separator" do
    headers = HTTP::Headers.new
    %w[A Etag X-Frame-Options Content-Length Strict-Transport-Security].each do |name|
      headers[name] = name
      headers[name.upcase]?.should eq(name)
      headers[name.downcase.tr("-", "_")]?.should eq(name)
      headers[name + "x"]?.should be_nil
    end
  end
end

describe Saci::EnvValue do
  it "follows writes and deletes made through ENV" do
    key = "SACI_SPEC_ENV_VALUE"
    ENV.delete(key)
    value = Saci::EnvValue.new(key)
    value.get.should be_nil
    ENV[key] = "one"
    value.get.should eq("one")
    ENV[key] = "two"
    value.get.should eq("two")
    ENV.delete(key)
    value.get.should be_nil
  end
end

describe Saci::ScratchBuffer do
  it "hands out cleared buffers and never the same one twice at a time" do
    Saci::ScratchBuffer.open do |outer|
      outer << "outer"
      Saci::ScratchBuffer.open do |inner|
        inner.should_not be(outer)
        inner.size.should eq(0)
        inner << "inner"
      end
      outer.to_s.should eq("outer")
    end
    Saci::ScratchBuffer.open(&.size.should(eq(0)))
  end

  it "drops buffers that grew too large" do
    grown = Saci::ScratchBuffer.checkout
    grown.write(Bytes.new(Saci::ScratchBuffer::MAX_CAPACITY + 1))
    Saci::ScratchBuffer.release(grown)
    held = Array.new(Saci::ScratchBuffer::MAX_IDLE + 1) { Saci::ScratchBuffer.checkout }
    held.any?(&.same?(grown)).should be_false
  end

  it "returns the buffer when the block raises" do
    seen = nil
    expect_raises(Exception, "boom") do
      Saci::ScratchBuffer.open do |buffer|
        seen = buffer
        buffer << "partial"
        raise "boom"
      end
    end
    seen.not_nil!.size.should eq(0)
  end
end

describe Saci::SqlQueryLabel do
  it "gives the same label from the cache" do
    ["SELECT * FROM posts", "BEGIN", "", "INSERT INTO posts (a) VALUES (1)"].each do |sql|
      2.times { Saci::SqlQueryLabel.cached(sql).should eq(Saci::SqlQueryLabel.for(sql)) }
    end
  end

  it "stays bounded" do
    (Saci::SqlQueryLabel::CACHE_SIZE + 10).times { |i| Saci::SqlQueryLabel.cached("SELECT #{i} FROM posts") }
    Saci::SqlQueryLabel.cached("SELECT 1 FROM posts").should eq(Saci::SqlQueryLabel.for("SELECT 1 FROM posts"))
  end
end

describe Saci::LogBackend do
  it "writes every entry, in order, by the time it closes" do
    io = IO::Memory.new
    backend = Saci.text_log_backend(io)
    log = Log.new("saci.spec", backend, :info)
    1000.times { |i| log.info { "entry-#{i}." } }
    backend.close
    io.to_s.scan(/entry-(\d+)\./).map(&.[1].to_i).should eq((0...1000).to_a)
  end

  it "writes without waiting for a close" do
    reader, writer = IO.pipe
    backend = Saci.text_log_backend(writer)
    Log.new("saci.spec", backend, :info).info { "right away" }
    reader.read_timeout = 2.seconds
    reader.gets.not_nil!.should contain("right away")
    backend.close
  end
end

describe "responses over a socket" do
  it "sends head and body intact for small, large and slowly read bodies" do
    sizes = [0, 1, 5_000, 32_767, 32_768, 32_769, 3_000_000]
    handler = HTTP::Handler::HandlerProc.new do |context|
      size = context.request.path.lchop('/').to_i
      context.response.headers["X-Size"] = size.to_s
      context.response.headers.add("Set-Cookie", "a=1")
      context.response.headers.add("Set-Cookie", "b=2")
      context.response.write(Bytes.new(size) { |i| (i % 251).to_u8 })
    end
    server = Saci::HTTPServer.new(handler)
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    begin
      client = HTTP::Client.new("127.0.0.1", address.port)
      3.times do
        sizes.each do |size|
          client.get("/#{size}") do |response|
            sleep 5.milliseconds if size > 1_000_000
            body = response.body_io.getb_to_end
            response.headers["X-Size"].should eq(size.to_s)
            response.headers.get("Set-Cookie").should eq(["a=1", "b=2"])
            body.size.should eq(size)
            body.each_with_index { |byte, i| fail "byte #{i} of #{size}" unless byte == (i % 251).to_u8 }
          end
        end
      end
    ensure
      server.close
    end
  end
end

describe "Saci::GCTuner overshoot" do
  it "grows while the process is over the limit and fades below it" do
    mb = 1024_u64 * 1024
    Saci::GCTuner.overshoot(0_u64, 24_u64 * mb, 20_u64 * mb).should eq(2_u64 * mb)
    Saci::GCTuner.overshoot(19_u64 * mb, 60_u64 * mb, 20_u64 * mb).should eq(20_u64 * mb)
    Saci::GCTuner.overshoot(2_u64 * mb, 12_u64 * mb, 20_u64 * mb).should eq(1_u64 * mb)
    Saci::GCTuner.overshoot(1_u64 * mb, 4_u64 * mb, 20_u64 * mb).should eq(0)
  end

  it "remembers memory outside the heap that the kernel dropped for a while" do
    mb = 1024_u64 * 1024
    outside = Saci::GCTuner.outside_heap(0_u64, 14_u64 * mb, 4_u64 * mb)
    outside.should eq(10_u64 * mb)
    Saci::GCTuner.outside_heap(outside, 6_u64 * mb, 4_u64 * mb).should be > 9_u64 * mb
    Saci::GCTuner.outside_heap(outside, 20_u64 * mb, 4_u64 * mb).should eq(16_u64 * mb)
    Saci::GCTuner.outside_heap(outside, 1_u64 * mb, 4_u64 * mb).should be > 0
  end
end

describe "HTML.escape" do
  it "escapes the same characters as the stdlib and shares strings without any" do
    HTML.escape(%(<a href="x">Tom & 'Jerry' é</a>)).should eq("&lt;a href=&quot;x&quot;&gt;Tom &amp; &#39;Jerry&#39; é&lt;/a&gt;")
    plain = "Praça da Sé 10"
    HTML.escape(plain).should be(plain)
    HTML.escape("").should eq("")
  end
end

describe "Saci::SecureHeaders.interpolate_csp_nonce" do
  it "replaces both placeholders wherever they are" do
    response = HTTP::Server::Response.new(IO::Memory.new)
    nonce = Saci::SecureHeaders.nonce_for(response)
    policy = "script-src 'self' 'nonce' 'unsafe-inline'; style-src 'nonce-{{nonce}}' {x}; img-src 'nonce'"
    Saci::SecureHeaders.interpolate_csp_nonce(policy, response).should eq(
      "script-src 'self' 'nonce-#{nonce}' 'unsafe-inline'; style-src 'nonce-#{nonce}' {x}; img-src 'nonce-#{nonce}'")
    Saci::SecureHeaders.interpolate_csp_nonce("default-src 'self'", response).should eq("default-src 'self'")
  end
end
