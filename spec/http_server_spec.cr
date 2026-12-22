require "spec"
require "http/client"
require "../src/saci"

class HttpServerBigController < Saci::Controller
  def show
    render plain: "x" * 300_000
  end

  def echo
    render plain: (params["data"]? || "").size.to_s
  end

  def ok
    render plain: "ok"
  end

  def events
    response.content_type = "text/event-stream"
    response.print "data: one\n\n"
    response.flush
    sleep 350.milliseconds
    response.print "data: two\n\n"
    response.flush
  end
end

describe Saci::HTTPServer do
  it "defaults to small, GC-friendly per-socket and websocket buffers" do
    config = Saci::Configuration.new
    config.socket_buffer_size.should eq(4000)
    config.websocket_buffer_size.should eq(2000)
  end

  it "applies the websocket buffer size and still assembles larger messages" do
    received = Channel(String).new(1)
    router = Saci::Router.new.draw do |r|
      r.websocket("/echo") { |socket, _ctx, _params| socket.on_message { |m| received.send(m) } }
    end
    Saci::TestSession.serve(router) do |app|
      HTTP::WebSocket.read_buffer_size.should eq(Saci.config.websocket_buffer_size)
      ws = HTTP::WebSocket.new(app.host, "/echo", app.port)
      spawn { ws.run }
      big = "z" * 50_000
      ws.send(big)
      select
      when m = received.receive
        m.should eq(big)
      when timeout(5.seconds)
        fail "no message"
      end
      ws.close
    end
  end

  it "streams bodies larger than the socket buffer both ways" do
    router = Saci::Router.new.draw do |r|
      r.get "/big", HttpServerBigController, :show
      r.post "/echo", HttpServerBigController, :echo
    end
    Saci::TestSession.serve(router) do |app|
      client = HTTP::Client.new(app.host, app.port)
      begin
        client.get("/big").body.size.should eq(300_000)
        client.post("/echo", form: {"data" => "y" * 200_000}).body.should eq("200000")
        client.get("/big").body.size.should eq(300_000)
      ensure
        client.close
      end
    end
  end

  it "keeps the stdlib buffer when configured with nil" do
    server = Saci::HTTPServer.new(->(ctx : HTTP::Server::Context) { ctx.response.print("ok") }, nil)
    server.socket_buffer_size.should be_nil
  end

  it "closes an idle keep-alive connection after keep_alive_timeout" do
    config = Saci::Configuration.new
    config.keep_alive_timeout = 150.milliseconds
    config.request_timeout = 2.seconds
    router = Saci::Router.new.draw do |r|
      r.get "/ok", HttpServerBigController, :ok
    end
    Saci::TestSession.serve(router, config: config) do |app|
      socket = TCPSocket.new(app.host, app.port)
      begin
        socket.print("GET /ok HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n")
        socket.read_timeout = 2.seconds
        started = Time.instant
        response = socket.gets_to_end
        elapsed = Time.instant - started
        response.should contain("200 OK")
        response.should contain("ok")
        elapsed.should be >= 100.milliseconds
        elapsed.should be < 1.5.seconds
      ensure
        socket.close rescue nil
      end
    end
  end

  it "cuts off a client that sends request headers slowly" do
    config = Saci::Configuration.new
    config.request_timeout = 200.milliseconds
    config.keep_alive_timeout = 2.seconds
    router = Saci::Router.new.draw do |r|
      r.get "/ok", HttpServerBigController, :ok
    end
    Saci::TestSession.serve(router, config: config) do |app|
      socket = TCPSocket.new(app.host, app.port)
      begin
        socket.print("GET /ok HTTP/1.1\r\nHost: local")
        socket.read_timeout = 2.seconds
        started = Time.instant
        closed = false
        begin
          closed = socket.read_byte.nil?
        rescue IO::Error
          closed = true
        end
        elapsed = Time.instant - started
        closed.should be_true
        elapsed.should be < 1.5.seconds
      ensure
        socket.close rescue nil
      end
    end
  end

  it "lets a slow upload finish while data keeps arriving" do
    config = Saci::Configuration.new
    config.request_timeout = 200.milliseconds
    router = Saci::Router.new.draw do |r|
      r.post "/echo", HttpServerBigController, :echo
    end
    Saci::TestSession.serve(router, config: config) do |app|
      socket = TCPSocket.new(app.host, app.port)
      begin
        body = "data=" + "z" * 50
        socket.print("POST /echo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" \
                     "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: #{body.bytesize}\r\n\r\n")
        body.each_char.each_slice(11) do |chunk|
          socket.print(chunk.join)
          socket.flush
          sleep 100.milliseconds
        end
        socket.read_timeout = 2.seconds
        response = socket.gets_to_end
        response.should contain("200 OK")
        response.should end_with("50")
      ensure
        socket.close rescue nil
      end
    end
  end

  it "keeps WebSocket connections alive past both timeouts" do
    config = Saci::Configuration.new
    config.request_timeout = 150.milliseconds
    config.keep_alive_timeout = 150.milliseconds
    router = Saci::Router.new.draw do |r|
      r.websocket("/echo") do |socket, _ctx, _params|
        socket.on_message { |message| socket.send("echo:#{message}") }
      end
    end
    Saci::TestSession.serve(router, config: config) do |app|
      ws = HTTP::WebSocket.new(app.host, "/echo", app.port)
      messages = Channel(String).new(1)
      ws.on_message { |message| messages.send(message) }
      spawn { ws.run }
      sleep 450.milliseconds
      ws.send("still alive")
      select
      when message = messages.receive
        message.should eq("echo:still alive")
      when timeout(2.seconds)
        fail "WebSocket was closed by the HTTP timeouts"
      end
      ws.close
    end
  end

  it "does not time out a streaming SSE response longer than both timeouts" do
    config = Saci::Configuration.new
    config.request_timeout = 150.milliseconds
    config.keep_alive_timeout = 150.milliseconds
    router = Saci::Router.new.draw do |r|
      r.get "/events", HttpServerBigController, :events
    end
    Saci::TestSession.serve(router, config: config) do |app|
      started = Time.instant
      response = app.get("/events")
      elapsed = Time.instant - started
      response.status_code.should eq(200)
      response.body.should contain("data: one")
      response.body.should contain("data: two")
      elapsed.should be >= 300.milliseconds
    end
  end
end
