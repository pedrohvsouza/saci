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

  def missing_param
    params.require(:name)
  end

  def routing_error
    raise Saci::RoutingError.new("no such thing")
  end
end

def request_pipeline_pages_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.get "/form", RequestPipelinePagesController, :form
    r.get "/api", RequestPipelinePagesController, :api
    r.get "/rendered-missing", RequestPipelinePagesController, :missing
    r.get "/rendered-bad", RequestPipelinePagesController, :bad
    r.get "/boom", RequestPipelinePagesController, :boom
    r.get "/missing-param", RequestPipelinePagesController, :missing_param
    r.get "/routing-error", RequestPipelinePagesController, :routing_error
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
end
