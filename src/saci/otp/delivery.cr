require "base64"
require "http/client"
require "json"
require "openssl"
require "uri"

module Saci
  module OTP
    struct Message
      getter to : String
      getter code : String
      getter body : String
      getter channel : Symbol
      getter purpose : String
      getter expires_at : Time

      def initialize(*, @to : String, @code : String, @body : String, @channel : Symbol, @purpose : String, @expires_at : Time)
      end
    end

    # Raised by HTTP delivery adapters. `status` is nil for transport errors.
    class DeliveryError < Exception
      getter provider : String
      getter status : Int32?
      getter body : String?

      def initialize(@provider : String, message : String, @status : Int32? = nil, @body : String? = nil)
        super("#{@provider} delivery failed: #{message}")
      end
    end

    # Delivery adapter interface. Assign an instance (or `:test`/`:log`)
    # to `Saci::OTP.delivery_method`.
    abstract class DeliveryMethod
      abstract def deliver(message : Message) : Nil
    end

    # Keeps messages in memory (`Saci::OTP.deliveries`, `last_code`).
    class TestDelivery < DeliveryMethod
      def deliver(message : Message) : Nil
        OTP.record_delivery(message)
      end
    end

    # Writes the message to `Saci.logger` instead of sending it
    # (development). The log line contains the code.
    class LogDelivery < DeliveryMethod
      def deliver(message : Message) : Nil
        Saci.logger.info { "OTP #{message.channel} to #{message.to} (#{message.purpose}): #{message.body}" }
      end
    end

    # Base for SMS/WhatsApp HTTP providers: explicit timeouts, provider
    # errors with the response body, and no leaked connections. Subclasses
    # build the request and call `post_json` or `post_form`:
    #
    # ```
    # class AcmeSms < Saci::OTP::HttpDeliveryMethod
    #   def deliver(message : Saci::OTP::Message) : Nil
    #     headers = HTTP::Headers{"Authorization" => "Bearer #{ENV["ACME_SMS_TOKEN"]}"}
    #     post_json("https://api.acme-sms.example/v1/messages", headers,
    #       {to: message.to, text: message.body}.to_json, provider: "acme")
    #   end
    # end
    # ```
    abstract class HttpDeliveryMethod < DeliveryMethod
      property connect_timeout : Time::Span = 10.seconds
      property read_timeout : Time::Span = 30.seconds

      private def post_json(url : String, headers : HTTP::Headers, body : String, provider : String) : HTTP::Client::Response
        headers = headers.dup
        headers["Content-Type"] = "application/json" unless headers.has_key?("Content-Type")
        post(url, headers, body, provider)
      end

      private def post_form(url : String, headers : HTTP::Headers, form : Hash(String, String), provider : String) : HTTP::Client::Response
        headers = headers.dup
        headers["Content-Type"] = "application/x-www-form-urlencoded"
        post(url, headers, URI::Params.encode(form), provider)
      end

      private def basic_auth(user : String, password : String) : String
        "Basic #{Base64.strict_encode("#{user}:#{password}")}"
      end

      private def post(url : String, headers : HTTP::Headers, body : String, provider : String) : HTTP::Client::Response
        uri = URI.parse(url)
        client = HTTP::Client.new(uri)
        client.connect_timeout = connect_timeout
        client.read_timeout = read_timeout
        client.write_timeout = read_timeout
        begin
          response = client.exec("POST", uri.request_target, headers, body)
          unless response.success?
            raise DeliveryError.new(provider, "HTTP #{response.status_code}", response.status_code, response.body)
          end
          response
        rescue ex : DeliveryError
          raise ex
        rescue ex : IO::Error | Socket::Error | OpenSSL::SSL::Error
          raise DeliveryError.new(provider, ex.message || ex.class.name)
        ensure
          client.close rescue nil
        end
      end
    end

    # POSTs `{"to", "body", "channel", "purpose"}` as JSON to your own
    # gateway (or a provider that accepts that shape). `token` is sent as
    # `Authorization: Bearer <token>`. The code itself is not sent apart
    # from the message body.
    class WebhookDelivery < HttpDeliveryMethod
      getter url : String
      getter token : String?

      def initialize(@url : String, @token : String? = nil, @headers : HTTP::Headers = HTTP::Headers.new)
      end

      def deliver(message : Message) : Nil
        headers = @headers.dup
        if token = @token
          headers["Authorization"] = "Bearer #{token}"
        end
        payload = {to: message.to, body: message.body, channel: message.channel.to_s, purpose: message.purpose}.to_json
        post_json(@url, headers, payload, provider: "webhook")
      end
    end

    # Twilio Programmable Messaging (SMS, and WhatsApp for messages whose
    # channel is `:whatsapp`). Credentials default to `TWILIO_ACCOUNT_SID`,
    # `TWILIO_AUTH_TOKEN` and `TWILIO_FROM` (a number or a Messaging
    # Service SID starting with `MG`).
    class TwilioDelivery < HttpDeliveryMethod
      getter api_base : String

      def initialize(@account_sid : String? = nil, @auth_token : String? = nil, @from : String? = nil,
                     @api_base : String = "https://api.twilio.com")
      end

      def deliver(message : Message) : Nil
        sid = setting(@account_sid, "TWILIO_ACCOUNT_SID")
        token = setting(@auth_token, "TWILIO_AUTH_TOKEN")
        from = setting(@from, "TWILIO_FROM")
        whatsapp = message.channel == :whatsapp
        form = {
          "To"   => whatsapp ? "whatsapp:#{message.to}" : message.to,
          "Body" => message.body,
        }
        if from.starts_with?("MG")
          form["MessagingServiceSid"] = from
        else
          form["From"] = whatsapp && !from.starts_with?("whatsapp:") ? "whatsapp:#{from}" : from
        end
        headers = HTTP::Headers{"Authorization" => basic_auth(sid, token)}
        post_form("#{@api_base.rstrip('/')}/2010-04-01/Accounts/#{URI.encode_path_segment(sid)}/Messages.json", headers, form, provider: "twilio")
      end

      private def setting(value : String?, env : String) : String
        found = value || ENV[env]?
        raise DeliveryError.new("twilio", "#{env} is not configured") if found.nil? || found.empty?
        found
      end
    end

    @@delivery : DeliveryMethod? = nil
    @@delivery_mutex = Mutex.new
    @@deliveries : Array(Message)? = nil
    @@deliveries_mutex = Mutex.new

    def self.delivery : DeliveryMethod
      @@delivery_mutex.synchronize { @@delivery ||= LogDelivery.new }
    end

    def self.delivery_method=(method : DeliveryMethod) : Nil
      @@delivery_mutex.synchronize { @@delivery = method }
    end

    # `:test` keeps messages in `deliveries`; `:log` (the default) writes
    # them to the log. Anything that costs money is an explicit adapter.
    def self.delivery_method=(name : Symbol) : Nil
      self.delivery_method = case name
                             when :test then TestDelivery.new
                             when :log  then LogDelivery.new
                             else
                               raise ArgumentError.new("Unknown OTP delivery method #{name.inspect} (expected :test or :log, or assign a Saci::OTP::DeliveryMethod)")
                             end
    end

    # Messages sent while the `:test` adapter is active.
    def self.deliveries : Array(Message)
      @@deliveries_mutex.synchronize { (@@deliveries || [] of Message).dup }
    end

    def self.clear_deliveries! : Nil
      @@deliveries_mutex.synchronize { @@deliveries.try(&.clear) }
    end

    def self.record_delivery(message : Message) : Nil
      @@deliveries_mutex.synchronize { (@@deliveries ||= [] of Message) << message }
    end

    # The last message sent (to `to`, when given, compared after
    # `normalize_phone`).
    def self.last_delivery(to : String? = nil) : Message?
      list = deliveries
      return list.last? if to.nil?
      phone = normalize_phone.call(to)
      list.reverse_each.find { |message| message.to == phone }
    end

    # The code of the last message sent (to `to`, when given). Test only:
    # with the `:test` adapter, the code is never stored anywhere else.
    def self.last_code(to : String? = nil) : String?
      last_delivery(to).try(&.code)
    end
  end
end
