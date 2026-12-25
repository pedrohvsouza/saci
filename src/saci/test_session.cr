require "http/request"
require "http/client/response"
require "json"
require "socket"
require "uri"

module Saci
  # Live-request test helper for request specs; exercises the full stack over
  # real HTTP without pulling `http/client` (and its TLS stack) into core.
  #
  # ```
  # Saci::TestSession.serve(router) do |app|
  #   app.sign_in_as(user)
  #   app.get("/posts").status_code.should eq(200)
  # end
  # ```
  #
  # A private `Configuration` can be passed via `config:`. `sign_in_as` writes
  # the session `Controller#login` would and enables the cookie jar; `cookies`
  # are sent with every request. `track_cookies` updates the jar from
  # `Set-Cookie` responses so logout/rotation sticks.
  # NOTE: the underlying TCP socket is not shareable; use one per fiber.
  class TestSession
    alias BodyType = String | Bytes | IO | Nil

    getter host : String
    getter port : Int32
    getter application : Application
    # Sent as the `Cookie` header of every request (unless the request
    # passes its own `Cookie` header).
    getter cookies : HTTP::Cookies = HTTP::Cookies.new
    # Stores `Set-Cookie` responses in `cookies`. Off by default, so specs
    # that do not use the jar see every request without a session.
    property? track_cookies : Bool = false

    @socket : TCPSocket? = nil

    # `port: 0` picks an ephemeral port (see `port` afterwards).
    def initialize(router : Router, host : String = "127.0.0.1", port : Int32 = 0,
                   config : Configuration = Saci.config)
      @host = host
      @application = Application.new(router, config)
      @application.boot
      @server = Saci::HTTPServer.new(@application.handler, config.socket_buffer_size,
        request_timeout: config.request_timeout,
        keep_alive_timeout: config.keep_alive_timeout)
      @port = @server.bind_tcp(host, port).port
      spawn { @server.listen }
      wait_until_ready!
    end

    def self.serve(router : Router, host : String = "127.0.0.1", port : Int32 = 0,
                   config : Configuration = Saci.config, & : TestSession ->) : Nil
      session = new(router, host, port, config)
      begin
        yield session
      ensure
        session.close
      end
    end

    # Generic escape hatch for methods without a dedicated helper. `form:`
    # encodes a Hash/NamedTuple URL-encoded with the form Content-Type;
    # `json:` serializes any JSON-serializable value with application/json.
    def request(method : String, path : String, headers : HTTP::Headers? = nil,
                body : BodyType = nil, *,
                form : Hash(String, String) | NamedTuple | Nil = nil,
                json = NOT_GIVEN) : HTTP::Client::Response
      headers, body = apply_body_options(headers, body, form, json)
      exec(method, path, headers, body)
    end

    def get(path : String, headers : HTTP::Headers? = nil) : HTTP::Client::Response
      exec("GET", path, headers)
    end

    def head(path : String, headers : HTTP::Headers? = nil) : HTTP::Client::Response
      exec("HEAD", path, headers)
    end

    def options(path : String, headers : HTTP::Headers? = nil, body : BodyType = nil) : HTTP::Client::Response
      exec("OPTIONS", path, headers, body)
    end

    def post(path : String, headers : HTTP::Headers? = nil, body : BodyType = nil, *,
             form : Hash(String, String) | NamedTuple | Nil = nil,
             json = NOT_GIVEN) : HTTP::Client::Response
      request("POST", path, headers, body, form: form, json: json)
    end

    def put(path : String, headers : HTTP::Headers? = nil, body : BodyType = nil, *,
            form : Hash(String, String) | NamedTuple | Nil = nil,
            json = NOT_GIVEN) : HTTP::Client::Response
      request("PUT", path, headers, body, form: form, json: json)
    end

    def patch(path : String, headers : HTTP::Headers? = nil, body : BodyType = nil, *,
              form : Hash(String, String) | NamedTuple | Nil = nil,
              json = NOT_GIVEN) : HTTP::Client::Response
      request("PATCH", path, headers, body, form: form, json: json)
    end

    def delete(path : String, headers : HTTP::Headers? = nil, body : BodyType = nil, *,
               form : Hash(String, String) | NamedTuple | Nil = nil,
               json = NOT_GIVEN) : HTTP::Client::Response
      request("DELETE", path, headers, body, form: form, json: json)
    end

    private struct NotGiven
    end

    private NOT_GIVEN = NotGiven.new

    private def apply_body_options(headers : HTTP::Headers?, body : BodyType,
                                   form : Hash(String, String) | NamedTuple | Nil, json) : {HTTP::Headers?, BodyType}
      if form
        raise ArgumentError.new("pass either form: or json:, not both") unless json.is_a?(NotGiven)
        headers = headers ? headers.dup : HTTP::Headers.new
        headers["Content-Type"] = "application/x-www-form-urlencoded"
        body = URI::Params.build do |builder|
          form.each { |key, value| builder.add(key.to_s, value.to_s) }
        end
      elsif !json.is_a?(NotGiven)
        headers = headers ? headers.dup : HTTP::Headers.new
        headers["Content-Type"] = "application/json"
        body = json.to_json
      end
      {headers, body}
    end

    # Logs `user` in for following requests: writes the session `login` would,
    # stores its cookie in `cookies` and enables `track_cookies`; any object with
    # `id` works. Signing in to another scope keeps existing scopes signed in.
    def sign_in_as(user, scope : Symbol = Saci::Auth::DEFAULT_SCOPE) : self
      config = Saci::Auth.config(scope)
      data = current_session_data
      data[config.session_key.to_s] = JSON::Any.new(Saci::Auth.session_id(user.id))
      if user.responds_to?(:session_token)
        data[config.token_key.to_s] = JSON::Any.new(user.session_token.to_s)
      else
        data.delete(config.token_key.to_s)
      end
      write_session(data)
      self
    end

    # Forgets the session cookie (the next requests are anonymous).
    def sign_out : self
      @cookies.delete(Session::COOKIE_KEY)
      self
    end

    # Signs out of one scope only; other scopes stay signed in.
    def sign_out(scope : Symbol) : self
      data = current_session_data
      Saci::Auth.config(scope).keys.each { |key| data.delete(key) }
      write_session(data)
      self
    end

    private def current_session_data : Hash(String, JSON::Any)
      payload = @cookies[Session::COOKIE_KEY]?.try(&.value)
      stored = Session.store.load(payload)
      @session_id = stored.try(&.id)
      stored.try(&.data.dup) || {} of String => JSON::Any
    end

    @session_id : String? = nil

    private def write_session(data : Hash(String, JSON::Any)) : Nil
      payload = Session.store.commit(@session_id || Session.generate_id, data)
      @cookies << HTTP::Cookie.new(Session::COOKIE_KEY, payload, path: "/")
      @track_cookies = true
    end

    private def exec(method : String, path : String, headers : HTTP::Headers?, body : BodyType = nil) : HTTP::Client::Response
      req_headers = headers ? headers.dup : HTTP::Headers.new
      unless @cookies.empty? || req_headers.has_key?("Cookie")
        @cookies.add_request_headers(req_headers)
      end
      req_headers["Host"] ||= "#{@host}:#{@port}"
      implicit_compression = {% if flag?(:without_zlib) %} false {% else %} !req_headers.has_key?("Accept-Encoding") {% end %}
      req_headers["Accept-Encoding"] = "gzip, deflate" if implicit_compression
      request = HTTP::Request.new(method, path, req_headers, body)
      response = send_request(request, method == "HEAD", implicit_compression)
      store_cookies(response) if @track_cookies
      response
    end

    private def send_request(request : HTTP::Request, ignore_body : Bool, decompress : Bool) : HTTP::Client::Response
      reused = !@socket.nil?
      sock = @socket || open_socket
      begin
        request.to_io(sock)
        sock.flush
        response = HTTP::Client::Response.from_io(sock, ignore_body: ignore_body, decompress: decompress)
        unless response.keep_alive?
          close_socket
        end
        response
      rescue ex : IO::Error | Socket::Error
        close_socket
        raise ex unless reused && !request.body.is_a?(IO)
        sock = open_socket
        request.to_io(sock)
        sock.flush
        response = HTTP::Client::Response.from_io(sock, ignore_body: ignore_body, decompress: decompress)
        close_socket unless response.keep_alive?
        response
      end
    end

    private def open_socket : TCPSocket
      sock = TCPSocket.new(@host, @port)
      sock.tcp_nodelay = true
      @socket = sock
    end

    private def close_socket : Nil
      if sock = @socket
        @socket = nil
        sock.close rescue nil
      end
    end

    private def store_cookies(response : HTTP::Client::Response) : Nil
      response.cookies.each do |cookie|
        if cookie.expired? || cookie.value.empty?
          @cookies.delete(cookie.name)
        else
          @cookies << HTTP::Cookie.new(cookie.name, cookie.value, path: cookie.path || "/")
        end
      end
    end

    def close : Nil
      close_socket
      @server.close
    rescue
      # Already closed — harmless in teardown paths.
    end

    private def wait_until_ready! : Nil
      deadline = Time.instant + 5.seconds
      loop do
        begin
          TCPSocket.new(@host, @port).close
          return
        rescue Socket::ConnectError
          raise "Saci::TestSession server did not boot in time" if Time.instant > deadline
          sleep 0.02.seconds
        end
      end
    end
  end
end
