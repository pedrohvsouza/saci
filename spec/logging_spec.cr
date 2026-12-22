require "spec"
require "../src/saci"

Saci.enable_multithreading!

class LoggingTagBackend < ::Log::Backend
  getter messages = [] of String
  @mutex = Mutex.new

  def initialize
    super(::Log::DispatchMode::Direct)
  end

  def write(entry : ::Log::Entry) : Nil
    @mutex.synchronize { @messages << entry.message }
  end
end

describe "logging" do
  it "filters sensitive parameters" do
    Saci.filter_params({"user" => "ada", "password" => "x", "user_token" => "y"}).should eq(
      {"user" => "ada", "password" => "[FILTERED]", "user_token" => "[FILTERED]"}
    )
  end

  it "filters via Params#filtered" do
    Saci::Params.new({"a" => "1", "password" => "x"}).filtered.should eq(
      {"a" => "1", "password" => "[FILTERED]"}
    )
  end

  it "matches exact keys and Regex entries besides substrings" do
    previous = Saci.filter_parameters
    begin
      Saci.filter_parameters = ["passw", "=code", /^secret_/]
      Saci.filter_params({
        "password"      => "x",
        "code"          => "123456",
        "CODE"          => "654321",
        "postal_code"   => "13000",
        "secret_key"    => "s",
        "my_secret_key" => "keep",
      }).should eq({
        "password"      => "[FILTERED]",
        "code"          => "[FILTERED]",
        "CODE"          => "[FILTERED]",
        "postal_code"   => "13000",
        "secret_key"    => "[FILTERED]",
        "my_secret_key" => "keep",
      })
    ensure
      Saci.filter_parameters = previous
    end
  end

  it "keeps allowlisted route path params unfiltered while filtering form fields" do
    previous_filters = Saci.filter_parameters
    previous_unfiltered = Saci.unfiltered_path_parameters
    previous_logger = Saci.logger
    backend = ::Log::MemoryBackend.new
    begin
      Saci.filter_parameters = ["=code"]
      Saci.unfiltered_path_parameters = ["code"]
      Saci.filter_params({"code" => "123456"}, {"code" => "123456"}).should eq(
        {"code" => "123456"}
      )
      Saci.logger = ::Log.new("saci", backend, ::Log::Severity::Debug)
      router = Saci::Router.new.draw do |r|
        r.get("/sectors/:code") { |ctx, _params| ctx.response.print("sector") }
        r.post("/login") { |ctx, _params| ctx.response.print("login") }
      end
      Saci::TestSession.serve(router) do |app|
        app.get("/sectors/4512506").status_code.should eq(200)
        headers = HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded"}
        app.post("/login", headers: headers, body: "code=123456").status_code.should eq(200)
      end
      messages = backend.entries.map(&.message)
      sector_line = messages.find!(&.includes?("GET /sectors/4512506"))
      sector_line.should contain(%("code" => "4512506"))
      sector_line.should_not contain("[FILTERED]")
      login_line = messages.find!(&.includes?("POST /login"))
      login_line.should contain(%("code" => "[FILTERED]"))
      login_line.should_not contain("123456")

      Saci.unfiltered_path_parameters = [] of String
      Saci.filter_params({"code" => "123456"}, {"code" => "123456"}).should eq(
        {"code" => "[FILTERED]"}
      )
    ensure
      Saci.logger = previous_logger
      Saci.filter_parameters = previous_filters
      Saci.unfiltered_path_parameters = previous_unfiltered
    end
  end

  it "builds request log lines" do
    line = Saci.request_log_line("GET", "/posts", 200, 3.24, {"a" => "1"}, "abc123")
    line.should contain("Completed 200")
    line.should contain("3.2ms")
    line.should contain("GET /posts")
    line.should contain(%({"a" => "1"}))
    line.should contain("[abc123]")
  end

  it "keeps tagged request log output byte-identical" do
    Saci.tagged("worker") do
      line = Saci.request_log_line("GET", "/posts", 200, 3.24, {"a" => "1"}, "abc123")
      line.should eq(%([worker] [abc123] Completed 200 in 3.2ms | GET /posts | params={"a" => "1"}))
    end
  end

  it "applies default request tags to repeated requests and cleans up nested tags" do
    previous_requests = Saci.log_requests
    previous_tags = Saci.log_tags
    begin
      Saci.log_requests = false
      Saci.log_tags = [:request_id, :method, :path] of String | Symbol
      router = Saci::Router.new.draw do |r|
        r.get("/tags") { |ctx, _params| ctx.response.print(Saci.current_tags.join("|")) }
      end
      Saci::TestSession.serve(router) do |app|
        2.times do
          parts = app.get("/tags").body.split("|")
          parts.size.should eq(3)
          parts[0].should_not be_empty
          parts[1].should eq("GET")
          parts[2].should eq("/tags")
        end
      end

      request = HTTP::Request.new("GET", "/nested")
      context = HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
      Saci.tagged("outer") do
        Saci.with_request_tags(context, "rid", "/nested") { Saci.current_tags }.should eq(["outer", "rid", "GET", "/nested"])
        Saci.current_tags.should eq(["outer"])
      end
      Saci.current_tags.should be_empty
      Saci.log_tags = [] of String | Symbol
      Saci.with_request_tags(context, "rid", "/nested") { Saci.current_tags }.should be_empty
    ensure
      Saci.log_requests = previous_requests
      Saci.log_tags = previous_tags
    end
  end

  it "delegates config.log_tags to Saci.log_tags" do
    previous = Saci.log_tags
    begin
      config = Saci::Configuration.new
      config.log_tags = ["worker", :method]
      Saci.log_tags.should eq(["worker", :method])
      config.log_tags.should eq(["worker", :method])
      Saci.log_tags = ["request_id"] of String | Symbol
      config.log_tags.should eq(["request_id"])
      config.log_tags = ["custom"]
      Saci.log_tags.should eq(["custom"])
    ensure
      Saci.log_tags = previous
    end
  end

  it "supports nested tagged contexts" do
    Saci.current_tags.should be_empty
    Saci.tagged("a", "b") do
      Saci.current_tags.should eq(["a", "b"])
      Saci.tagged("c") do
        Saci.current_tags.should eq(["a", "b", "c"])
      end
      Saci.current_tags.should eq(["a", "b"])
    end
    Saci.current_tags.should be_empty
  end

  it "keeps tags isolated across fibers" do
    done = Channel(String).new(2)
    spawn do
      Saci.tagged("one") do
        sleep 0.05.seconds
        done.send(Saci.current_tags.join(","))
      end
    end
    spawn do
      Saci.tagged("two") do
        sleep 0.05.seconds
        done.send(Saci.current_tags.join(","))
      end
    end
    [done.receive, done.receive].sort.should eq(["one", "two"])
  end

  it "isolates nested tagged logging across many fibers" do
    previous_logger = Saci.logger
    backend = LoggingTagBackend.new
    Saci.logger = ::Log.new("saci", backend, ::Log::Severity::Info)
    fibers = 32
    rounds = 20
    done = Channel(Exception?).new(fibers)
    begin
      fibers.times do |i|
        spawn do
          begin
            rounds.times do |j|
              Saci.tagged("fiber-#{i}") do
                Saci.current_tags.should eq(["fiber-#{i}"])
                Saci.tagged("round-#{j}") do
                  Saci.current_tags.should eq(["fiber-#{i}", "round-#{j}"])
                  line = Saci.request_log_line("GET", "/items/#{i}", 200, 1.5,
                    {} of String => String, "rid-#{i}-#{j}")
                  line.should start_with("[fiber-#{i}] [round-#{j}] [rid-#{i}-#{j}]")
                  Saci.logger.info { line }
                  Fiber.yield
                  Saci.current_tags.should eq(["fiber-#{i}", "round-#{j}"])
                end
                Saci.current_tags.should eq(["fiber-#{i}"])
              end
              Saci.current_tags.should be_empty
            end
            done.send(nil)
          rescue ex
            done.send(ex)
          end
        end
      end
      fibers.times do
        if ex = done.receive
          raise ex
        end
      end
      Saci.current_tags.should be_empty
      backend.messages.size.should eq(fibers * rounds)
      backend.messages.each do |message|
        match = message.match(/^\[fiber-(\d+)\] \[round-(\d+)\] \[rid-(\d+)-(\d+)\]/)
        match.should_not be_nil
        m = match.not_nil!
        m[1].should eq(m[3])
        m[2].should eq(m[4])
      end
    ensure
      Saci.logger = previous_logger
    end
  end

  it "unwinds nested tags when a block raises" do
    expect_raises(Exception, "boom") do
      Saci.tagged("outer") do
        Saci.tagged("inner") do
          Saci.current_tags.should eq(["outer", "inner"])
          raise "boom"
        end
      end
    end
    Saci.current_tags.should be_empty
    Saci.tagged("after") { Saci.current_tags.should eq(["after"]) }
    Saci.current_tags.should be_empty
  end

  it "emits request ids and completed lines" do
    Saci.log_requests.should be_true
    router = Saci::Router.new.draw do |r|
      r.get("/ping") { |ctx, _params| ctx.response.print("pong") }
    end
    Saci::TestSession.serve(router) do |app|
      resp = app.get("/ping?password=secret")
      resp.status_code.should eq(200)
      resp.headers["X-Request-Id"]?.should_not be_nil
    end
  end
end
