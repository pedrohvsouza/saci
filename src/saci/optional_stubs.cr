# Compile-time hints for opt-in features that were not required. These
# stubs only raise when an app actually uses the missing API, and the real
# definitions loaded by the feature files replace them; keeping the guards
# as macros/stub methods adds no runtime symbols to apps that do not use
# the feature. Each stub must keep the exact signature of the real
# definition, or both overloads coexist and the stub wins.
module Saci
  module Job
    def self.queue_adapter
      {% raise "Saci::Job.queue_adapter requires the job feature: add `require \"saci/job\"` to your app" %}
    end

    def self.queue_adapter=(name : Symbol)
      {% raise "Saci::Job.queue_adapter= requires the job feature: add `require \"saci/job\"` to your app" %}
    end

    class Base
      macro inherited
        {% unless @top_level.has_constant?("Saci") && @top_level.constant("Saci").has_constant?("Job") && @top_level.constant("Saci").constant("Job").has_constant?("Db") %}
          {% raise "Saci::Job::Base requires the job feature: add `require \"saci/job\"` to your app" %}
        {% end %}
      end

      def self.perform_later(payload)
        {% raise "Saci::Job::Base.perform_later requires the job feature: add `require \"saci/job\"` to your app" %}
      end

      def self.perform_now(payload)
        {% raise "Saci::Job::Base.perform_now requires the job feature: add `require \"saci/job\"` to your app" %}
      end
    end
  end

  module Storage
    def self.valid_key?(key : String)
      {% raise "Saci::Storage.valid_key? requires the storage feature: add `require \"saci/storage\"` to your app" %}
    end

    def self.upload(data : Bytes | IO | String, filename : String, content_type : String = "application/octet-stream", public : Bool? = nil)
      {% raise "Saci::Storage.upload requires the storage feature: add `require \"saci/storage\"` to your app" %}
    end

    def self.download(key : String)
      {% raise "Saci::Storage.download requires the storage feature: add `require \"saci/storage\"` to your app" %}
    end

    def self.exists?(key : String)
      {% raise "Saci::Storage.exists? requires the storage feature: add `require \"saci/storage\"` to your app" %}
    end

    def self.signed_url(key : String, base : String = "/files", expires_in : Time::Span = 5.minutes, service_name : String? = nil)
      {% raise "Saci::Storage.signed_url requires the storage feature: add `require \"saci/storage\"` to your app" %}
    end

    def self.public_url(key : String, base : String = "/files", service_name : String? = nil)
      {% raise "Saci::Storage.public_url requires the storage feature: add `require \"saci/storage\"` to your app" %}
    end
  end

  module Mailbox
    def self.mount(router : Saci::Router, path : String = "/rails/action_mailbox/:provider/inbound_emails")
      {% raise "Saci::Mailbox.mount requires the mailbox feature: add `require \"saci/mailbox\"` to your app" %}
    end

    def self.ensure_schema!(db : DB::Database | DB::Connection = Saci::Record.connection)
      {% raise "Saci::Mailbox.ensure_schema! requires the mailbox feature: add `require \"saci/mailbox\"` to your app" %}
    end

    abstract class Base
      macro inherited
        {% unless @top_level.has_constant?("Saci") && @top_level.constant("Saci").has_constant?("Mailbox") && @top_level.constant("Saci").constant("Mailbox").has_constant?("Router") %}
          {% raise "Saci::Mailbox::Base requires the mailbox feature: add `require \"saci/mailbox\"` to your app" %}
        {% end %}
      end
    end
  end

  module Recurring
    def self.every(span : Time::Span, name : String, &block : ->)
      {% raise "Saci::Recurring.every requires the recurring feature: add `require \"saci/recurring\"` to your app" %}
    end

    def self.cron(expr : String, name : String, time_zone : String | Time::Location | Nil = nil, &block : ->)
      {% raise "Saci::Recurring.cron requires the recurring feature: add `require \"saci/recurring\"` to your app" %}
    end

    def self.daily(at : String, name : String, time_zone : String | Time::Location | Nil = nil, &block : ->)
      {% raise "Saci::Recurring.daily requires the recurring feature: add `require \"saci/recurring\"` to your app" %}
    end

    def self.configure(store : Symbol? = nil, db : DB::Database? = nil,
                       lock_timeout : Time::Span? = nil, run_retention : Time::Span? = nil,
                       time_zone : String | Time::Location | Nil = nil)
      {% raise "Saci::Recurring.configure requires the recurring feature: add `require \"saci/recurring\"` to your app" %}
    end

    def self.start(tick : Time::Span = 30.seconds)
      {% raise "Saci::Recurring.start requires the recurring feature: add `require \"saci/recurring\"` to your app" %}
    end

    def self.stop
      {% raise "Saci::Recurring.stop requires the recurring feature: add `require \"saci/recurring\"` to your app" %}
    end

    def self.reset!
      {% raise "Saci::Recurring.reset! requires the recurring feature: add `require \"saci/recurring\"` to your app" %}
    end
  end

  module OTP
    def self.create_table(migration : Saci::Record::Migration, if_not_exists : Bool = true)
      {% raise "Saci::OTP.create_table requires the OTP feature: add `require \"saci/otp\"` to your app" %}
    end

    def self.send_code(to : String, purpose : String | Symbol = "login", ip : String? = nil, channel : Symbol = :sms)
      {% raise "Saci::OTP.send_code requires the OTP feature: add `require \"saci/otp\"` to your app" %}
    end

    def self.verify(to : String, code : String, purpose : String | Symbol = "login", ip : String? = nil)
      {% raise "Saci::OTP.verify requires the OTP feature: add `require \"saci/otp\"` to your app" %}
    end

    def self.pending?(to : String, purpose : String | Symbol = "login")
      {% raise "Saci::OTP.pending? requires the OTP feature: add `require \"saci/otp\"` to your app" %}
    end

    def self.prune(now : Time = Time.utc)
      {% raise "Saci::OTP.prune requires the OTP feature: add `require \"saci/otp\"` to your app" %}
    end

    def self.ensure_schema!(db : DB::Database | DB::Connection = Saci::Record.connection)
      {% raise "Saci::OTP.ensure_schema! requires the OTP feature: add `require \"saci/otp\"` to your app" %}
    end
  end

  module TOTP
    def self.random_secret(bytes : Int32 = 20)
      {% raise "Saci::TOTP requires the OTP feature: add `require \"saci/otp\"` to your app" %}
    end

    def self.code(secret : String, time : Time = Time.utc, digits : Int32 = 6, period : Int32 = 30)
      {% raise "Saci::TOTP requires the OTP feature: add `require \"saci/otp\"` to your app" %}
    end

    def self.verify(secret : String, code : String, time : Time = Time.utc,
                    drift : Int32 = 1, digits : Int32 = 6, period : Int32 = 30)
      {% raise "Saci::TOTP requires the OTP feature: add `require \"saci/otp\"` to your app" %}
    end
  end

  class Record::Base
    macro has_one_attached(name, service = nil, mirror = nil, sanitize = false)
      {% raise "has_one_attached requires the storage feature: add `require \"saci/storage\"` to your app" %}
    end

    macro has_many_attached(name, service = nil, mirror = nil, sanitize = false)
      {% raise "has_many_attached requires the storage feature: add `require \"saci/storage\"` to your app" %}
    end

    macro has_two_factor(secret_column = :otp_secret, enabled_column = :two_factor_enabled,
                         issuer = nil, digits = 6, period = 30, drift = 1)
      {% raise "has_two_factor requires the OTP feature: add `require \"saci/otp\"` to your app" %}
    end
  end

  module Mailer
    class Mail
      def deliver_later(wait : Time::Span? = nil, wait_until : Time? = nil, queue : String? = nil) : Nil
        {% raise "Saci::Mailer::Mail#deliver_later requires the job feature: add `require \"saci/job\"` to your app" %}
      end
    end
  end

  module Fetch
    def self.get(url : String, *args, **opts)
      {% raise "Saci::Fetch requires the fetch feature: add `require \"saci/fetch\"` to your app" %}
    end

    def self.post(url : String, *args, **opts)
      {% raise "Saci::Fetch requires the fetch feature: add `require \"saci/fetch\"` to your app" %}
    end
  end

  module GraphQL
    class Schema
      def initialize(*args, **opts)
        {% raise "Saci::GraphQL requires the graphql feature: add `require \"saci/graphql\"` to your app" %}
      end
    end
  end

  module Office
    module XLSX
      def self.generate(*args, **opts)
        {% raise "Saci::Office requires the office feature: add `require \"saci/office\"` to your app" %}
      end
    end
  end

  module OpenAPI
    def self.generate(*args, **opts)
      {% raise "Saci::OpenAPI requires the openapi feature: add `require \"saci/openapi\"` to your app" %}
    end
  end

  module Audit
    def self.record(*args, **opts)
      {% raise "Saci::Audit requires the audit feature: add `require \"saci/audit\"` to your app" %}
    end
  end

  module SystemTest
    def self.available?
      {% raise "Saci::SystemTest requires the system_test feature: add `require \"saci/system_test\"` to your app" %}
    end
  end
end
