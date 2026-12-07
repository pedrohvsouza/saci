require "spec"
require "http/client"
require "../src/saci"

class HttpServerNoDelayController < Saci::Controller
  def show
    render plain: "x" * 12_000
  end
end

describe "Saci::HTTPServer TCP_NODELAY" do
  # A keep-alive response larger than the socket buffer goes out in more than
  # one write. Without TCP_NODELAY, Nagle holds the tail until the client's
  # delayed ACK (~40ms on Linux), so every request after the first stalls.
  it "does not stall keep-alive responses larger than the socket buffer" do
    router = Saci::Router.new.draw do |r|
      r.get "/body", HttpServerNoDelayController, :show
    end
    Saci::TestSession.serve(router) do |app|
      client = HTTP::Client.new(app.host, app.port)
      begin
        client.get("/body").body.size.should eq(12_000)
        timings = Array.new(10) do
          elapsed = Time.measure { client.get("/body").body.size.should eq(12_000) }
          elapsed.total_milliseconds
        end
        timings.sort[timings.size // 2].should be < 20.0
      ensure
        client.close
      end
    end
  end
end
