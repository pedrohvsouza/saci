require "spec"
require "../src/saci"

class RequestPipelineWebhookController < Saci::Controller
  SECRET = "it's a secret"

  def incoming
    render json: {
      raw:          raw_body,
      request_raw:  request.raw_body,
      action:       params["action"]?,
      valid:        verify_hmac_signature(header: "X-Hub-Signature-256", secret: SECRET),
      valid_value:  verify_hmac_signature(header: request.headers["X-Hub-Signature-256"]?, secret: SECRET),
      valid_custom: verify_hmac_signature(
        header: request.headers["X-Custom-Signature"]?,
        secret: SECRET,
        prefix: "v1=",
        algorithm: :sha512,
      ),
    }
  end
end

def request_pipeline_webhook_router : Saci::Router
  Saci::Router.new.draw do |r|
    r.post "/webhook", RequestPipelineWebhookController, :incoming
  end
end

describe "raw request body and HMAC verification" do
  it "keeps exact JSON bytes after params parsing" do
    body = %({"action":"opened","text":"olá\\n","n":1}\n)

    Saci::TestSession.serve(request_pipeline_webhook_router) do |app|
      response = app.post("/webhook", HTTP::Headers{"Content-Type" => "application/json"}, body)
      response.status_code.should eq(200)
      data = JSON.parse(response.body)
      data["raw"].as_s.should eq(body)
      data["request_raw"].as_s.should eq(body)
      data["action"].as_s.should eq("opened")
    end
  end

  it "accepts a valid GitHub-style signature and rejects a tampered body" do
    secret = RequestPipelineWebhookController::SECRET
    body = %({"action":"opened"})
    signature = "sha256=#{OpenSSL::HMAC.hexdigest(:sha256, secret, body)}"
    custom_signature = "v1=#{OpenSSL::HMAC.hexdigest(:sha512, secret, body)}"
    headers = HTTP::Headers{
      "Content-Type"        => "application/json",
      "X-Hub-Signature-256" => signature,
      "X-Custom-Signature"  => custom_signature,
    }

    Saci::TestSession.serve(request_pipeline_webhook_router) do |app|
      valid = JSON.parse(app.post("/webhook", headers, body).body)
      valid["valid"].as_bool.should be_true
      valid["valid_value"].as_bool.should be_true
      valid["valid_custom"].as_bool.should be_true

      tampered = JSON.parse(app.post("/webhook", headers, %({"action":"closed"})).body)
      tampered["valid"].as_bool.should be_false
      tampered["valid_value"].as_bool.should be_false
      tampered["valid_custom"].as_bool.should be_false
    end
  end

  it "respects the request body size limit" do
    config = Saci::Configuration.new
    config.max_request_body = 64
    body = %({"action":"opened"})
    signature = "sha256=#{OpenSSL::HMAC.hexdigest(:sha256, RequestPipelineWebhookController::SECRET, body)}"
    headers = HTTP::Headers{
      "Content-Type"        => "application/json",
      "X-Hub-Signature-256" => signature,
    }

    Saci::TestSession.serve(request_pipeline_webhook_router, config: config) do |app|
      valid = app.post("/webhook", headers, body)
      valid.status_code.should eq(200)
      JSON.parse(valid.body)["raw"].as_s.should eq(body)

      oversized = app.post("/webhook", headers, %({"action":"#{"x" * 100}"}))
      oversized.status_code.should eq(413)
    end
  end
end
