require "spec"
require "../src/saci"

class RequestPipelineHealthController < Saci::Controller
  def show
    render text: "healthy"
  end
end

def request_pipeline_ssl_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/up", RequestPipelineHealthController, :show
    r.get "/healthz", RequestPipelineHealthController, :show
    r.get "/health", RequestPipelineHealthController, :show
    r.get "/hook", RequestPipelineHealthController, :show
    r.get "/app", RequestPipelineHealthController, :show
  end
end

def request_pipeline_with_force_ssl(&)
  previous = Saci.force_ssl
  Saci.force_ssl = true
  begin
    yield
  ensure
    Saci.force_ssl = previous
  end
end

describe "SSL redirect exclusions" do
  it "excludes the configured healthcheck path by default for routed paths" do
    config = Saci::Configuration.new
    config.middleware.delete(Saci::Middleware::HealthCheck)

    request_pipeline_with_force_ssl do
      Saci::TestSession.serve(request_pipeline_ssl_router, config: config) do |app|
        healthy = app.get("/up", HTTP::Headers{"Host" => "app-web-123:3000"})
        healthy.status_code.should eq(200)
        healthy.body.should eq("healthy")

        redirected = app.get("/app", HTTP::Headers{"Host" => "app-web-123:3000"})
        redirected.status_code.should eq(301)
        redirected.headers["Location"].should eq("https://app-web-123:3000/app")
      end
    end
  end

  it "uses a custom healthcheck_path for the default exclusion" do
    config = Saci::Configuration.new
    config.healthcheck_path = "/healthz"
    config.middleware.delete(Saci::Middleware::HealthCheck)

    request_pipeline_with_force_ssl do
      Saci::TestSession.serve(request_pipeline_ssl_router, config: config) do |app|
        app.get("/healthz", HTTP::Headers{"Host" => "app-web-123:3000"}).status_code.should eq(200)
        app.get("/up", HTTP::Headers{"Host" => "app-web-123:3000"}).status_code.should eq(301)
      end
    end
  end

  it "excludes configured paths and proc matches" do
    paths = Saci::Configuration.new
    paths.healthcheck_path = nil
    paths.middleware.delete(Saci::Middleware::HealthCheck)
    paths.ssl_options.redirect_exclude = ["/health"]

    request_pipeline_with_force_ssl do
      Saci::TestSession.serve(request_pipeline_ssl_router, config: paths) do |app|
        app.get("/health", HTTP::Headers{"Host" => "app-web-123:3000"}).status_code.should eq(200)
        app.get("/app", HTTP::Headers{"Host" => "app-web-123:3000"}).status_code.should eq(301)
      end
    end

    proc_config = Saci::Configuration.new
    proc_config.healthcheck_path = nil
    proc_config.middleware.delete(Saci::Middleware::HealthCheck)
    proc_config.ssl_options.redirect_exclude = ->(request : HTTP::Request) { request.path == "/hook" }

    request_pipeline_with_force_ssl do
      Saci::TestSession.serve(request_pipeline_ssl_router, config: proc_config) do |app|
        app.get("/hook", HTTP::Headers{"Host" => "app-web-123:3000"}).status_code.should eq(200)
        app.get("/app", HTTP::Headers{"Host" => "app-web-123:3000"}).status_code.should eq(301)
      end
    end
  end
end
