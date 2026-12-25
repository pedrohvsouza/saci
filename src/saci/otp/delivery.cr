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
    # to `Saci::OTP.delivery_method`. For built-in HTTP SMS adapters
    # (`WebhookDelivery`, `TwilioDelivery`), `require "saci/otp/providers"`.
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
