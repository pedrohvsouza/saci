require "spec"
require "file_utils"
require "../src/saci"
require "../src/saci/otp"
require "../src/saci/otp/providers"

{% if env("PG_URL") %}
  require "pg"
{% end %}

include Saci::OTP::TestHelpers

OTP_TMP = "/tmp/saci_otp_spec"

class CreateOtpCodesSpec < Saci::Record::Migration
  def change
    Saci::OTP.create_table(self)
  end
end

class OtpFailingDelivery < Saci::OTP::DeliveryMethod
  def deliver(message : Saci::OTP::Message) : Nil
    raise Saci::OTP::DeliveryError.new("fake", "provider down")
  end
end

class OtpHttpSink
  getter requests = [] of {String, HTTP::Headers, String}

  def initialize(@status_code : Int32 = 201)
    @server = HTTP::Server.new do |context|
      @requests << {context.request.path, context.request.headers, context.request.body.try(&.gets_to_end) || ""}
      context.response.status_code = @status_code
      context.response.content_type = "application/json"
      context.response.print(%({"sid":"SM1"}))
    end
  end

  def run(& : String ->) : Nil
    address = @server.bind_tcp("127.0.0.1", 0)
    spawn { @server.listen }
    begin
      yield "http://127.0.0.1:#{address.port}"
    ensure
      @server.close rescue nil
    end
  end
end

private def otp_defaults! : Nil
  Saci::OTP.code_length = 6
  Saci::OTP.expires_in = 10.minutes
  Saci::OTP.max_attempts = 5
  Saci::OTP.resend_cooldown = 60.seconds
  Saci::OTP.phone_limit = 5
  Saci::OTP.phone_period = 1.hour
  Saci::OTP.ip_limit = 20
  Saci::OTP.ip_period = 1.hour
  Saci::OTP.verify_ip_limit = 50
  Saci::OTP.verify_ip_period = 1.hour
  Saci::OTP.verify_phone_limit = 20
  Saci::OTP.verify_phone_period = 1.hour
  Saci::OTP.auto_create_table = true
  Saci::OTP.message = "Your verification code is %{code}"
  Saci::OTP.delivery_method = :test
  Saci::OTP.clear_deliveries!
  Saci::Throttle.clear_counts!
end

private def otp_rows(db) : Array(String)
  rows = [] of String
  db.query("SELECT recipient_key, purpose, code_digest, attempts, sent_at, expires_at FROM saci_otp_codes") do |rs|
    rs.each do
      rows << [rs.read(String), rs.read(String), rs.read(String), rs.read(Int64), rs.read(Int64), rs.read(Int64)].join("|")
    end
  end
  rows
end

private def otp_core_scenario(db) : Nil
  otp_defaults!
  db.exec("DELETE FROM saci_otp_codes") rescue nil

  result = Saci::OTP.send_code("+55 (19) 99999-0000", purpose: "login", ip: "10.0.0.1")
  result.sent?.should be_true
  result.expires_at.not_nil!.should be_close(Time.utc + 10.minutes, 5.seconds)
  message = Saci::OTP.last_delivery.not_nil!
  message.to.should eq("+5519999990000")
  message.channel.should eq(:sms)
  code = last_otp_code("+5519999990000").not_nil!
  code.size.should eq(6)
  message.body.should eq("Your verification code is #{code}")

  rows = otp_rows(db)
  rows.size.should eq(1)
  rows.first.should_not contain(code)
  rows.first.should_not contain("5519999990000")
  Saci::OTP.pending?("+5519999990000").should be_true

  again = Saci::OTP.send_code("+5519999990000", ip: "10.0.0.1")
  again.status.should eq(Saci::OTP::SendStatus::Cooldown)
  again.retry_after.not_nil!.should be_close(60, 2)
  Saci::OTP.deliveries.size.should eq(1)

  Saci::OTP.verify("+5519999990000", code, purpose: "signup").status.should eq(Saci::OTP::VerifyStatus::NotFound)
  wrong = code == "000000" ? "111111" : "000000"
  bad = Saci::OTP.verify("+5519999990000", wrong)
  bad.status.should eq(Saci::OTP::VerifyStatus::Invalid)
  bad.attempts_left.should eq(4)
  ok = Saci::OTP.verify("+55 19 99999-0000", "#{code[0, 3]} #{code[3..]}")
  ok.verified?.should be_true
  Saci::OTP.verify("+5519999990000", code).status.should eq(Saci::OTP::VerifyStatus::NotFound)
  Saci::OTP.pending?("+5519999990000").should be_false
  otp_rows(db).should be_empty

  Saci::OTP.max_attempts = 2
  Saci::OTP.send_code("+5519888880000").sent?.should be_true
  code = last_otp_code("+5519888880000").not_nil!
  wrong = code == "000000" ? "111111" : "000000"
  Saci::OTP.verify("+5519888880000", wrong).attempts_left.should eq(1)
  Saci::OTP.verify("+5519888880000", wrong).attempts_left.should eq(0)
  locked = Saci::OTP.verify("+5519888880000", code)
  locked.status.should eq(Saci::OTP::VerifyStatus::TooManyAttempts)
  Saci::OTP.pending?("+5519888880000").should be_false

  Saci::OTP.max_attempts = 5
  Saci::OTP.resend_cooldown = 0.seconds
  Saci::OTP.send_code("+5519888880000").sent?.should be_true
  first = last_otp_code("+5519888880000").not_nil!
  Saci::OTP.send_code("+5519888880000").sent?.should be_true
  second = last_otp_code("+5519888880000").not_nil!
  if first != second
    Saci::OTP.verify("+5519888880000", first).status.should eq(Saci::OTP::VerifyStatus::Invalid)
  end
  Saci::OTP.verify("+5519888880000", second).verified?.should be_true

  Saci::OTP.expires_in = 100.milliseconds
  Saci::OTP.send_code("+5519777770000").sent?.should be_true
  code = last_otp_code("+5519777770000").not_nil!
  sleep 150.milliseconds
  Saci::OTP.verify("+5519777770000", code).status.should eq(Saci::OTP::VerifyStatus::Expired)
  otp_rows(db).should be_empty

  Saci::OTP.send_code("+5519666660000").sent?.should be_true
  sleep 150.milliseconds
  Saci::OTP.prune.should eq(1)
  otp_rows(db).should be_empty
  otp_defaults!
end

describe Saci::OTP do
  before_all do
    ENV["SECRET_KEY_BASE"] ||= "otp-spec-secret-" + "x" * 64
  end

  it "sends, stores only hashes, verifies once, and enforces cooldown, attempts and expiry (SQLite)" do
    Dir.mkdir_p(OTP_TMP)
    path = File.join(OTP_TMP, "otp_#{Random::Secure.hex(4)}.db")
    previous = (Saci::Record.connection.as?(DB::Database) rescue nil)
    previous_store = Saci::Throttle.store
    db = DB.open("sqlite3://#{path}")
    Saci::Record.assign_primary(db)
    begin
      Saci::Throttle.store = :db
      otp_core_scenario(db)
    ensure
      Saci::Throttle.store = previous_store
      db.close rescue nil
      Saci::Record.assign_primary(previous) if previous
      FileUtils.rm_rf(path)
    end
  end

  describe "with a database" do
    path = ""
    previous = nil.as(DB::Database?)

    before_each do
      Dir.mkdir_p(OTP_TMP)
      path = File.join(OTP_TMP, "otp_#{Random::Secure.hex(4)}.db")
      previous = (Saci::Record.connection.as?(DB::Database) rescue nil)
      Saci::Record.assign_primary(DB.open("sqlite3://#{path}"))
      Saci::Throttle.store = Saci::Throttle::MemoryStore.new
      otp_defaults!
    end

    after_each do
      otp_defaults!
      Saci::Record.connection.as(DB::Database).close rescue nil
      if db = previous
        Saci::Record.assign_primary(db)
      end
      FileUtils.rm_rf(path)
    end

    it "limits sends per phone and per IP through Saci::Throttle" do
      Saci::OTP.resend_cooldown = 0.seconds
      Saci::OTP.phone_limit = 2
      Saci::OTP.ip_limit = 3
      2.times { Saci::OTP.send_code("+5511100000000", ip: "10.0.0.9").sent?.should be_true }
      limited = Saci::OTP.send_code("+5511100000000", ip: "10.0.0.8")
      limited.status.should eq(Saci::OTP::SendStatus::Throttled)
      limited.retry_after.not_nil!.should be > 0

      Saci::OTP.send_code("+5511100000001", ip: "10.0.0.9").sent?.should be_true
      Saci::OTP.send_code("+5511100000002", ip: "10.0.0.9").status.should eq(Saci::OTP::SendStatus::Throttled)
      Saci::OTP.send_code("+5511100000002", ip: "10.0.0.7").sent?.should be_true
      Saci::OTP.deliveries.size.should eq(4)
    end

    it "limits verifications per IP" do
      Saci::OTP.verify_ip_limit = 2
      Saci::OTP.send_code("+5511200000000").sent?.should be_true
      2.times { Saci::OTP.verify("+5511200000000", "1", ip: "10.1.1.1").status.should_not eq(Saci::OTP::VerifyStatus::Throttled) }
      code = last_otp_code.not_nil!
      Saci::OTP.verify("+5511200000000", code, ip: "10.1.1.1").status.should eq(Saci::OTP::VerifyStatus::Throttled)
      Saci::OTP.verify("+5511200000000", code, ip: "10.1.1.2").verified?.should be_true
    end

    it "limits verifications per phone across IPs and codes" do
      Saci::OTP.resend_cooldown = 0.seconds
      Saci::OTP.verify_ip_limit = 50
      Saci::OTP.verify_phone_limit = 2
      phone = "+5511900000000"
      other = "+5511900000001"
      Saci::OTP.send_code(phone).sent?.should be_true
      first = last_otp_code(phone).not_nil!
      wrong = first == "000000" ? "111111" : "000000"
      Saci::OTP.verify(phone, wrong, ip: "10.2.0.1").status.should eq(Saci::OTP::VerifyStatus::Invalid)
      Saci::OTP.send_code(phone).sent?.should be_true
      second = last_otp_code(phone).not_nil!
      Saci::OTP.verify(phone, wrong, ip: "10.2.0.2").status.should eq(Saci::OTP::VerifyStatus::Invalid)
      throttled = Saci::OTP.verify(phone, second, ip: "10.2.0.3")
      throttled.status.should eq(Saci::OTP::VerifyStatus::Throttled)
      throttled.retry_after.not_nil!.should be > 0

      Saci::OTP.send_code(other).sent?.should be_true
      other_code = last_otp_code(other).not_nil!
      Saci::OTP.verify(other, other_code, ip: "10.2.0.4").verified?.should be_true
    end

    it "resets the per-phone verification window after its period" do
      Saci::OTP.verify_phone_limit = 1
      Saci::OTP.verify_phone_period = 1.second
      phone = "+5511910000000"
      Saci::OTP.send_code(phone).sent?.should be_true
      code = last_otp_code(phone).not_nil!
      wrong = code == "000000" ? "111111" : "000000"
      Saci::OTP.verify(phone, wrong, ip: "10.3.0.1").status.should eq(Saci::OTP::VerifyStatus::Invalid)
      Saci::OTP.verify(phone, code, ip: "10.3.0.2").status.should eq(Saci::OTP::VerifyStatus::Throttled)
      sleep 1.1.seconds
      Saci::OTP.verify(phone, code, ip: "10.3.0.3").verified?.should be_true
    end

    it "requires the generated migration when auto_create_table is off" do
      Saci::OTP.auto_create_table = false
      error = expect_raises(Saci::OTP::MissingTableError) do
        Saci::OTP.send_code("+5511920000000")
      end
      error.message.not_nil!.should contain("saci generate otp")
      error.message.not_nil!.should contain("saci_otp_codes")

      db = Saci::Record.connection.as(DB::Database)
      Saci::Record::Migrator.migrate(db, [CreateOtpCodesSpec] of Saci::Record::Migration.class)
      Saci::OTP.send_code("+5511920000000").sent?.should be_true
    end

    it "keeps purposes apart" do
      Saci::OTP.send_code("+5511300000000", purpose: :login).sent?.should be_true
      login = last_otp_code.not_nil!
      Saci::OTP.send_code("+5511300000000", purpose: :confirm_phone).sent?.should be_true
      confirm = last_otp_code.not_nil!
      Saci::OTP.verify("+5511300000000", confirm, purpose: :confirm_phone).verified?.should be_true
      Saci::OTP.verify("+5511300000000", login, purpose: :login).verified?.should be_true
    end

    it "removes the code when delivery fails so the user can retry" do
      Saci::OTP.delivery_method = OtpFailingDelivery.new
      expect_raises(Saci::OTP::DeliveryError, /provider down/) { Saci::OTP.send_code("+5511400000000") }
      Saci::OTP.pending?("+5511400000000").should be_false
      Saci::OTP.delivery_method = :test
      Saci::OTP.send_code("+5511400000000").sent?.should be_true
    end

    it "renders the message template, supports WhatsApp and custom code lengths" do
      Saci::OTP.code_length = 8
      Saci::OTP.expires_in = 5.minutes
      Saci::OTP.message = "%{code} is your %{purpose} code (%{minutes} min)"
      Saci::OTP.send_code("+5511500000000", purpose: "login", channel: :whatsapp).sent?.should be_true
      message = last_otp_message.not_nil!
      message.code.size.should eq(8)
      message.code.should match(/\A\d{8}\z/)
      message.channel.should eq(:whatsapp)
      message.body.should eq("#{message.code} is your login code (5 min)")
    end

    it "rejects blank recipients and unknown adapters" do
      expect_raises(ArgumentError, /blank/) { Saci::OTP.send_code(" - ") }
      expect_raises(ArgumentError, /Unknown OTP delivery method/) { Saci::OTP.delivery_method = :sms }
    end

    it "provides spec assertions" do
      assert_otp_sent { Saci::OTP.send_code("+5511600000000") }
      assert_no_otp_sent { Saci::OTP.send_code("+5511600000000") }
      expect_raises(Saci::OTP::TestHelpers::AssertionFailed) { assert_otp_sent(2) { Saci::OTP.send_code("+5511600000001") } }
      last_otp_code("+5511600000000").should_not be_nil
      last_otp_code("+5500000000000").should be_nil
    end

    it "logs with the :log adapter" do
      Saci::OTP.delivery_method = :log
      Saci::OTP.send_code("+5511700000000").sent?.should be_true
      Saci::OTP.deliveries.should be_empty
    end

    it "creates its table from a migration helper" do
      db = Saci::Record.connection.as(DB::Database)
      Saci::Record::Migrator.migrate(db, [CreateOtpCodesSpec] of Saci::Record::Migration.class)
      db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE name = 'idx_saci_otp_codes_expires_at'").as(Int64).should eq(1)
      Saci::OTP.send_code("+5511800000000").sent?.should be_true
    end

    it "runs the migration over a table created at runtime with or without the index" do
      db = Saci::Record.connection.as(DB::Database)
      Saci::OTP.ensure_schema!(db)
      Saci::Record::Migrator.migrate(db, [CreateOtpCodesSpec] of Saci::Record::Migration.class)
      db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'saci_otp_codes'").as(Int64).should eq(1)
      db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'idx_saci_otp_codes_expires_at'").as(Int64).should eq(1)

      db.exec("DROP INDEX idx_saci_otp_codes_expires_at")
      db.exec("DELETE FROM schema_migrations WHERE name = 'CreateOtpCodesSpec'")
      Saci::Record::Migrator.migrate(db, [CreateOtpCodesSpec] of Saci::Record::Migration.class)
      db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'saci_otp_codes'").as(Int64).should eq(1)
      db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'idx_saci_otp_codes_expires_at'").as(Int64).should eq(1)
    end

    it "builds the same columns from the migration and runtime DDL" do
      db = Saci::Record.connection.as(DB::Database)
      Saci::OTP.ensure_schema!(db)
      runtime = Saci::Record.select_rows("PRAGMA table_info(saci_otp_codes)", db: db).map { |r| r.map(&.to_s) }
      db.exec("DROP TABLE saci_otp_codes")
      Saci::Record::Migrator.migrate(db, [CreateOtpCodesSpec] of Saci::Record::Migration.class)
      migration = Saci::Record.select_rows("PRAGMA table_info(saci_otp_codes)", db: db).map { |r| r.map(&.to_s) }
      runtime.should_not be_empty
      migration.should eq(runtime)
    end
  end

  describe "HTTP adapters" do
    message = Saci::OTP::Message.new(to: "+5519999990000", code: "123456", body: "Code 123456",
      channel: :sms, purpose: "login", expires_at: Time.utc)

    it "posts JSON to a webhook with a bearer token" do
      sink = OtpHttpSink.new
      sink.run do |base|
        Saci::OTP::WebhookDelivery.new("#{base}/sms", token: "t0k").deliver(message)
      end
      path, headers, body = sink.requests.first
      path.should eq("/sms")
      headers["Authorization"].should eq("Bearer t0k")
      headers["Content-Type"].should eq("application/json")
      JSON.parse(body).should eq(JSON.parse(%({"to":"+5519999990000","body":"Code 123456","channel":"sms","purpose":"login"})))
    end

    it "sends SMS and WhatsApp through Twilio" do
      sink = OtpHttpSink.new
      sink.run do |base|
        twilio = Saci::OTP::TwilioDelivery.new("AC1", "secret", "+15550001111", api_base: base)
        twilio.deliver(message)
        twilio.deliver(Saci::OTP::Message.new(to: "+5519999990000", code: "1", body: "Code 1",
          channel: :whatsapp, purpose: "login", expires_at: Time.utc))
        Saci::OTP::TwilioDelivery.new("AC1", "secret", "MG123", api_base: base).deliver(message)
      end
      path, headers, body = sink.requests[0]
      path.should eq("/2010-04-01/Accounts/AC1/Messages.json")
      headers["Authorization"].should eq("Basic #{Base64.strict_encode("AC1:secret")}")
      form = URI::Params.parse(body)
      form["To"].should eq("+5519999990000")
      form["From"].should eq("+15550001111")
      form["Body"].should eq("Code 123456")
      whatsapp = URI::Params.parse(sink.requests[1][2])
      whatsapp["To"].should eq("whatsapp:+5519999990000")
      whatsapp["From"].should eq("whatsapp:+15550001111")
      URI::Params.parse(sink.requests[2][2])["MessagingServiceSid"].should eq("MG123")
    end

    it "raises DeliveryError with the provider status and body" do
      sink = OtpHttpSink.new(500)
      error = nil
      sink.run do |base|
        begin
          Saci::OTP::WebhookDelivery.new("#{base}/sms").deliver(message)
        rescue ex : Saci::OTP::DeliveryError
          error = ex
        end
      end
      error.not_nil!.status.should eq(500)
      error.not_nil!.provider.should eq("webhook")
      error.not_nil!.body.should eq(%({"sid":"SM1"}))
      saved_sid = ENV["TWILIO_ACCOUNT_SID"]?
      ENV.delete("TWILIO_ACCOUNT_SID")
      begin
        expect_raises(Saci::OTP::DeliveryError, /TWILIO_ACCOUNT_SID is not configured/) do
          Saci::OTP::TwilioDelivery.new(nil, "x", "y").deliver(message)
        end
      ensure
        ENV["TWILIO_ACCOUNT_SID"] = saved_sid if saved_sid
      end
      expect_raises(Saci::OTP::DeliveryError, /webhook delivery failed/) do
        Saci::OTP::WebhookDelivery.new("http://127.0.0.1:1/sms").deliver(message)
      end
    end
  end

  {% if env("PG_URL") %}
    it "works on PostgreSQL" do
      db = Saci::Record.establish_connection("otp_spec_pg", ENV["PG_URL"])
      previous_store = Saci::Throttle.store
      begin
        db.exec("DROP TABLE IF EXISTS saci_otp_codes")
        db.exec("DROP TABLE IF EXISTS saci_throttle_counters")
        Saci::OTP.database = db
        Saci::Throttle.store = Saci::Throttle::DbStore.new(database: "otp_spec_pg")
        otp_core_scenario(db)
        Saci::OTP.resend_cooldown = 0.seconds
        Saci::OTP.phone_limit = 1
        Saci::OTP.send_code("+5512100000000").sent?.should be_true
        Saci::OTP.send_code("+5512100000000").status.should eq(Saci::OTP::SendStatus::Throttled)
      ensure
        otp_defaults!
        Saci::OTP.database = nil
        Saci::Throttle.store = previous_store
        db.exec("DROP TABLE IF EXISTS saci_otp_codes")
        db.exec("DROP TABLE IF EXISTS saci_throttle_counters")
        Saci::Record.remove_connection("otp_spec_pg")
      end
    end

    it "matches information_schema columns between migration and runtime DDL on PostgreSQL" do
      db = Saci::Record.establish_connection("otp_schema_pg", ENV["PG_URL"])
      previous_db = Saci::OTP.database
      query = -> do
        rows = [] of Tuple(String, String, Int32?, String, String?)
        db.query(
          "SELECT column_name, data_type, character_maximum_length, is_nullable, column_default " \
          "FROM information_schema.columns WHERE table_schema = current_schema() AND table_name = $1 " \
          "ORDER BY ordinal_position",
          Saci::OTP::TABLE
        ) do |rs|
          rs.each do
            rows << {rs.read(String), rs.read(String), rs.read(Int32?), rs.read(String), rs.read(String?)}
          end
        end
        rows
      end
      begin
        Saci::OTP.database = db
        db.exec("DROP TABLE IF EXISTS saci_otp_codes")
        db.exec("DELETE FROM schema_migrations WHERE name = 'CreateOtpCodesSpec'") rescue nil
        Saci::Record::Migrator.migrate(db, [CreateOtpCodesSpec] of Saci::Record::Migration.class)
        from_migration = query.call
        db.exec("DROP TABLE IF EXISTS saci_otp_codes")
        Saci::OTP.ensure_schema!(db)
        from_runtime = query.call
        from_migration.should_not be_empty
        from_runtime.should eq(from_migration)

        # The generated migration is rerunnable over the runtime-created table.
        db.exec("DELETE FROM schema_migrations WHERE name = 'CreateOtpCodesSpec'") rescue nil
        Saci::Record::Migrator.migrate(db, [CreateOtpCodesSpec] of Saci::Record::Migration.class)
        db.scalar("SELECT COUNT(*) FROM pg_indexes WHERE schemaname = current_schema() AND indexname = 'idx_saci_otp_codes_expires_at'").as(Int64).should eq(1)
      ensure
        Saci::OTP.database = previous_db
        db.exec("DROP TABLE IF EXISTS saci_otp_codes") rescue nil
        db.exec("DELETE FROM schema_migrations WHERE name = 'CreateOtpCodesSpec'") rescue nil
        Saci::Record.remove_connection("otp_schema_pg")
      end
    end
  {% else %}
    pending "OTP on PostgreSQL (set PG_URL at compile time)" do
    end
  {% end %}
end
