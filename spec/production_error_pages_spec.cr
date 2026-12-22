require "spec"
require "../src/saci"

class RequestPipelinePagesController < Saci::Controller
  def form
    render_template "spec_status/oops", layout: false, status: 422
  end

  def api
    render json: {errors: ["invalid"]}, status: 422
  end

  def missing
    render text: "rendered missing", status: 404
  end

  def bad
    render text: "rendered bad", status: 400
  end

  def boom
    raise "pipeline boom"
  end

  def late
    response.print("partial")
    raise "late pipeline boom"
  end

  def missing_param
    params.require(:name)
  end

  def routing_error
    raise Saci::RoutingError.new("no such thing")
  end
end

class DevErrorPagesController < Saci::Controller
  def boom
    raise "dev boom <script>alert('pwn')</script>"
  end
end

def dev_error_page_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/dev-boom", DevErrorPagesController, :boom
  end
end

def request_pipeline_pages_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/form", RequestPipelinePagesController, :form
    r.get "/api", RequestPipelinePagesController, :api
    r.get "/rendered-missing", RequestPipelinePagesController, :missing
    r.get "/rendered-bad", RequestPipelinePagesController, :bad
    r.get "/boom", RequestPipelinePagesController, :boom
    r.get "/late", RequestPipelinePagesController, :late
    r.get "/missing-param", RequestPipelinePagesController, :missing_param
    r.get "/routing-error", RequestPipelinePagesController, :routing_error
  end
end

class ShowExceptionsTrackingOutput < IO
  getter data = IO::Memory.new
  getter writes = 0
  @closed = false

  def read(slice : Bytes) : Int32
    raise IO::Error.new("write-only")
  end

  def write(slice : Bytes) : Nil
    @writes += 1
    @data.write(slice)
  end

  def flush : Nil
  end

  def close : Nil
    @closed = true
  end

  def closed? : Bool
    @closed
  end
end

def request_pipeline_with_env(name : String, value : String, &)
  previous = ENV[name]?
  ENV[name] = value
  begin
    yield
  ensure
    if previous
      ENV[name] = previous
    else
      ENV.delete(name)
    end
  end
end

describe "production error pages" do
  it "keeps rendered error responses and replaces exception responses" do
    request_pipeline_with_env("APP_ENV", "production") do
      Saci::TestSession.serve(request_pipeline_pages_router, config: Saci::Configuration.new) do |app|
        html = HTTP::Headers{"Accept" => "text/html"}

        form = app.get("/form", html)
        form.status_code.should eq(422)
        form.body.should contain("<p>oops</p>")
        form.body.should_not contain("422 Unprocessable")

        api = app.get("/api", HTTP::Headers{"Accept" => "application/json"})
        api.status_code.should eq(422)
        JSON.parse(api.body)["errors"][0].as_s.should eq("invalid")

        missing = app.get("/rendered-missing", html)
        missing.status_code.should eq(404)
        missing.body.should eq("rendered missing")

        bad = app.get("/rendered-bad", html)
        bad.status_code.should eq(400)
        bad.body.should eq("rendered bad")

        boom = app.get("/boom", html)
        boom.status_code.should eq(500)
        boom.body.should contain("500 Internal Server Error")
        boom.body.should_not contain("pipeline boom")

        late = app.get("/late", html)
        late.status_code.should eq(500)
        late.body.should contain("500 Internal Server Error")
        late.body.should_not contain("partial")
        late.body.should_not contain("late pipeline boom")

        parameter = app.get("/missing-param", html)
        parameter.status_code.should eq(400)
        parameter.body.should contain("400 Bad Request")

        routing = app.get("/routing-error", html)
        routing.status_code.should eq(404)
        routing.body.should contain("404 Not Found")

        unmatched = app.get("/nowhere", html)
        unmatched.status_code.should eq(404)
        unmatched.body.should contain("404 Not Found")

        unmatched_api = app.get("/nowhere", HTTP::Headers{"Accept" => "application/json"})
        unmatched_api.status_code.should eq(404)
        unmatched_api.body.should eq("404 Not Found\n")
      end
    end
  end

  it "renders the generic error pages in staging" do
    request_pipeline_with_env("APP_ENV", "staging") do
      Saci::TestSession.serve(request_pipeline_pages_router, config: Saci::Configuration.new) do |app|
        html = HTTP::Headers{"Accept" => "text/html"}

        boom = app.get("/boom", html)
        boom.status_code.should eq(500)
        boom.body.should contain("500 Internal Server Error")
        boom.body.should_not contain("pipeline boom")

        missing = app.get("/nowhere", html)
        missing.status_code.should eq(404)
        missing.body.should contain("404 Not Found")
      end
    end
  end

  it "streams successful responses through without buffering or copying" do
    config = Saci::Configuration.new
    config.exceptions_app = Saci::Exceptions::App.new do |context, status, _exception|
      Saci::Middleware.respond_text(context.response, status, "error #{status}")
    end
    middleware = Saci::Middleware::ShowExceptions.new(config)

    tracking = ShowExceptionsTrackingOutput.new
    response = HTTP::Server::Response.new(IO::Memory.new)
    response.output = tracking
    context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/stream"), response)
    observed = ""
    middleware.next = ->(ctx : HTTP::Server::Context) do
      ctx.response.print("first")
      observed = tracking.data.to_s
      ctx.response.print("-second")
      ctx.response.flush
      nil
    end

    middleware.call(context)
    observed.should eq("first")
    tracking.data.to_s.should eq("first-second")
    tracking.writes.should eq(2)
  end

  it "replaces an unflushed partial response when downstream raises after writing" do
    config = Saci::Configuration.new
    config.exceptions_app = Saci::Exceptions::App.new do |context, status, exception|
      Saci::Middleware.respond_text(context.response, status, "custom #{status} #{exception.try(&.message)}")
    end
    middleware = Saci::Middleware::ShowExceptions.new(config)

    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/boom"), response)
    middleware.next = ->(ctx : HTTP::Server::Context) do
      ctx.response.print("partial")
      raise "late boom"
    end

    middleware.call(context)
    response.close
    wire = io.to_s
    wire.should contain("HTTP/1.1 500 Internal Server Error")
    wire.should contain("custom 500 late boom")
    wire.should_not contain("partial")
  end

  it "replaces responses when downstream raises before writing" do
    config = Saci::Configuration.new
    config.exceptions_app = Saci::Exceptions::App.new do |context, status, exception|
      Saci::Middleware.respond_text(context.response, status, "custom #{status} #{exception.try(&.message)}")
    end
    middleware = Saci::Middleware::ShowExceptions.new(config)

    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/boom"), response)
    middleware.next = ->(ctx : HTTP::Server::Context) do
      raise "early boom"
    end

    middleware.call(context)
    response.close
    wire = io.to_s
    wire.should contain("HTTP/1.1 500 Internal Server Error")
    wire.should contain("custom 500 early boom")
  end
end

describe "development error page" do
  it "renders a rich local HTML page with source, traces, filtered params and redacted headers" do
    Saci.show_detailed_exceptions = true
    request_pipeline_with_env("APP_ENV", "development") do
      Saci::TestSession.serve(dev_error_page_router, config: Saci::Configuration.new) do |app|
        response = app.get(
          "/dev-boom?name=Ada&password=supersecret&token=anothersecret",
          HTTP::Headers{
            "Accept"              => "text/html",
            "Authorization"       => "Bearer auth-secret",
            "Cookie"              => "session=cookie-secret",
            "X-Api-Key"           => "api-secret",
            "Proxy-Authorization" => "Basic proxy-secret",
            "X-Custom"            => "visible-header",
          }
        )
        response.status_code.should eq(500)
        response.headers["Content-Type"].should contain("text/html")
        body = response.body

        body.should contain("500 Internal Server Error")
        body.should contain("dev boom")
        body.should contain("&lt;script&gt;")
        body.should_not contain("<script>")
        body.should contain("GET /dev-boom")

        body.should contain("Source Code")
        body.should contain("spec/production_error_pages_spec.cr")
        body.should contain("def boom")
        body.should contain("error-line")

        body.should contain("Application Trace")
        body.should contain("<summary>Full Trace</summary>")

        body.should contain("Filtered Params")
        body.should contain("Ada")
        body.should contain("[FILTERED]")
        body.should_not contain("supersecret")
        body.should_not contain("anothersecret")

        body.should contain("Request Headers")
        body.should contain("visible-header")
        body.should_not contain("auth-secret")
        body.should_not contain("cookie-secret")
        body.should_not contain("api-secret")
        body.should_not contain("proxy-secret")

        body.should contain("Request Metadata")
        body.should contain("Remote IP")
        body.should contain("development")
        body.should contain(Saci::VERSION)
        body.should_not contain("<link")
      end
    end
  ensure
    Saci.show_detailed_exceptions = nil
  end

  it "keeps JSON responses for non-HTML API requests in development" do
    Saci.show_detailed_exceptions = true
    request_pipeline_with_env("APP_ENV", "development") do
      Saci::TestSession.serve(dev_error_page_router, config: Saci::Configuration.new) do |app|
        api = app.get("/dev-boom?password=secret", HTTP::Headers{"Accept" => "application/json"})
        api.status_code.should eq(500)
        api.headers["Content-Type"].should contain("application/json")
        JSON.parse(api.body)["error"].as_s.should eq("Internal Server Error")
        api.body.should_not contain("dev boom")
        api.body.should_not contain("Source Code")
        api.body.should_not contain("secret")

        plain = app.get("/dev-boom", HTTP::Headers{"Accept" => "text/plain"})
        plain.status_code.should eq(500)
        plain.headers["Content-Type"].should contain("application/json")
        plain.body.should_not contain("dev boom")

        remote = app.get("/dev-boom", HTTP::Headers{"Accept" => "text/html", "Host" => "example.com"})
        remote.status_code.should eq(500)
        remote.headers["Content-Type"].should contain("application/json")
        remote.body.should_not contain("dev boom")
      end
    end
  ensure
    Saci.show_detailed_exceptions = nil
  end

  it "leaves the default production exceptions app untouched" do
    ex = Exception.new("production detail <script>must not leak</script>")
    io = IO::Memory.new
    request = HTTP::Request.new("GET", "/boom", HTTP::Headers{"Accept" => "text/html"})
    response = HTTP::Server::Response.new(io)
    context = HTTP::Server::Context.new(request, response)
    Saci::Exceptions.default_app.call(context, 500, ex)
    response.close
    wire = io.to_s
    wire.should contain("500 Internal Server Error")
    wire.should contain("Saci could not complete")
    wire.should_not contain("production detail")
    wire.should_not contain("Application Trace")
    wire.should_not contain("Source Code")
  end
end
