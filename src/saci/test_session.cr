require "http/client"
require "json"
require "socket"
require "uri"

module Saci
  # Live-request test helper for request specs — exercises the full
  # router/controller/middleware stack over real HTTP without a deployment.
  #
  # A private `Saci::Configuration` can be passed so examples do not mutate the
  # process-wide configuration:
  #
  # ```
  # config = Saci::Configuration.new
  # config.public_file_server.root = "spec/fixtures/public"
  #
  # Saci::TestSession.serve(router, config: config) do |app|
  #   app.get("/assets/app.css")
  # end
  # ```
  #
  # `sign_in_as(user)` logs a user in for the following requests, the way
  # `Controller#login` would, without posting a login form:
  #
  # ```
  # Saci::TestSession.serve(router) do |app|
  #   app.sign_in_as(User.create!(email: "a@example.com", password: "secret123"))
  #   app.get("/posts").status_code.should eq(200)
  # end
  # ```
  #
  # Cookies in `cookies` are sent with every request. Once `track_cookies`
  # is on (`sign_in_as` turns it on), `Set-Cookie` responses update the
  # jar like a browser, so a logout or a session rotation sticks.
  #
  # NOTE: the underlying `HTTP::Client` is not shareable — drive
  # concurrent load with one client (or session) per fiber.
  class TestSession
    getter host : String
    getter port : Int32
    getter application : Application
    # Sent as the `Cookie` header of every request (unless the request
    # passes its own `Cookie` header).
    getter cookies : HTTP::Cookies = HTTP::Cookies.new
    # Stores `Set-Cookie` responses in `cookies`. Off by default, so specs
    # that do not use the jar see every request without a session.
    property? track_cookies : Bool = false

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
      @client = HTTP::Client.new(host, @port)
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
                body : HTTP::Client::BodyType = nil, *,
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

    def options(path : String, headers : HTTP::Headers? = nil, body : HTTP::Client::BodyType = nil) : HTTP::Client::Response
      exec("OPTIONS", path, headers, body)
    end

    def post(path : String, headers : HTTP::Headers? = nil, body : HTTP::Client::BodyType = nil, *,
             form : Hash(String, String) | NamedTuple | Nil = nil,
             json = NOT_GIVEN) : HTTP::Client::Response
      request("POST", path, headers, body, form: form, json: json)
    end

    def put(path : String, headers : HTTP::Headers? = nil, body : HTTP::Client::BodyType = nil, *,
            form : Hash(String, String) | NamedTuple | Nil = nil,
            json = NOT_GIVEN) : HTTP::Client::Response
      request("PUT", path, headers, body, form: form, json: json)
    end

    def patch(path : String, headers : HTTP::Headers? = nil, body : HTTP::Client::BodyType = nil, *,
              form : Hash(String, String) | NamedTuple | Nil = nil,
              json = NOT_GIVEN) : HTTP::Client::Response
      request("PATCH", path, headers, body, form: form, json: json)
    end

    def delete(path : String, headers : HTTP::Headers? = nil, body : HTTP::Client::BodyType = nil, *,
               form : Hash(String, String) | NamedTuple | Nil = nil,
               json = NOT_GIVEN) : HTTP::Client::Response
      request("DELETE", path, headers, body, form: form, json: json)
    end

    private struct NotGiven
    end

    private NOT_GIVEN = NotGiven.new

    private def apply_body_options(headers : HTTP::Headers?, body : HTTP::Client::BodyType,
                                   form : Hash(String, String) | NamedTuple | Nil, json) : {HTTP::Headers?, HTTP::Client::BodyType}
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

    # Logs `user` in for the following requests: writes the session
    # `Controller#login` would (the id, as a String, under the scope's
    # `session_key`, plus `session_token` when the record has one) through
    # the active `Session.store`, puts its cookie in `cookies` and turns on
    # `track_cookies`. Duck-typed like `login`: any object with `id` works.
    # Signing in to another scope keeps the scopes already signed in:
    #
    # ```
    # app.sign_in_as(staff, scope: :staff)
    # app.sign_in_as(citizen, scope: :citizen)
    # ```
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

    private def exec(method : String, path : String, headers : HTTP::Headers?, body : HTTP::Client::BodyType = nil) : HTTP::Client::Response
      unless @cookies.empty? || headers.try(&.has_key?("Cookie"))
        headers = headers ? headers.dup : HTTP::Headers.new
        @cookies.add_request_headers(headers)
      end
      response = @client.exec(method, path, headers, body)
      store_cookies(response) if @track_cookies
      response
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
      @client.close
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
