require "../saci"
require "crypto/subtle"
require "openssl/hmac"
require "./secrets"
require "./throttle"
require "./record"
require "./totp"
require "./two_factor"
require "./otp/delivery"
require "./otp/test_helpers"

module Saci
  # One-time codes sent to a phone number (SMS, WhatsApp), for sign-in or
  # confirming a number. Authenticator apps are `Saci::TOTP`.
  #
  # ```
  # # config/initializers/otp.cr
  # Saci::OTP.delivery_method = Saci::OTP::TwilioDelivery.new # or :log / :test / your adapter
  # Saci::OTP.message = "Your Acme code is %{code}. It expires in %{minutes} minutes."
  #
  # # Sending (controller)
  # result = Saci::OTP.send_code(params["phone"], purpose: "login", ip: Saci::Throttle.client_ip(context))
  # case result.status
  # when .sent?      then redirect_to "/login/code"
  # when .cooldown?  then flash["alert"] = "Wait #{result.retry_after}s before asking again"
  # when .throttled? then head :too_many_requests
  # end
  #
  # # Checking
  # check = Saci::OTP.verify(params["phone"], params["code"], purpose: "login", ip: Saci::Throttle.client_ip(context))
  # login(user) if check.verified?
  # ```
  #
  # Storage: one row per phone and purpose in `saci_otp_codes`, holding an
  # HMAC of the code (keyed by `secret_key_base`), never the code itself,
  # and an HMAC of the phone instead of the number. A code expires after
  # `expires_in`, is locked after `max_attempts` wrong guesses, and is
  # deleted when verified, so it works once. A new code for the same phone
  # and purpose replaces the old one, but not before `resend_cooldown`.
  #
  # Every send counts against `Saci::Throttle` twice, per phone
  # (`phone_limit` per `phone_period`) and per IP (`ip_limit` per
  # `ip_period`), because each message costs money; verifications count
  # per IP (`verify_ip_limit` per `verify_ip_period`) and per phone
  # (`verify_phone_limit` per `verify_phone_period`), so rotating IPs or
  # requesting new codes does not reset guesses. The counters live in
  # `Throttle.store`, so use `Saci::Throttle.store = :db` (or Redis) when
  # more than one process sends codes.
  #
  # The table lives in the primary database (or `OTP.database=`) and is
  # created on first use, or from a migration with
  # `Saci::OTP.create_table(self)` (generate one with `saci generate otp`).
  # Set `OTP.auto_create_table = false` in production to forbid runtime DDL.
  # Run `Saci::OTP.prune` from a recurring job to delete expired rows.
  module OTP
    TABLE = "saci_otp_codes"

    class MissingTableError < Exception
    end

    enum SendStatus
      Sent
      Cooldown
      Throttled
    end

    enum VerifyStatus
      Verified
      Invalid
      Expired
      TooManyAttempts
      NotFound
      Throttled
    end

    struct SendResult
      getter status : SendStatus
      getter retry_after : Int32?
      getter expires_at : Time?

      def initialize(@status : SendStatus, @retry_after : Int32? = nil, @expires_at : Time? = nil)
      end

      def sent? : Bool
        @status.sent?
      end
    end

    struct VerifyResult
      getter status : VerifyStatus
      getter attempts_left : Int32?
      getter retry_after : Int32?

      def initialize(@status : VerifyStatus, @attempts_left : Int32? = nil, @retry_after : Int32? = nil)
      end

      def verified? : Bool
        @status.verified?
      end
    end

    macro lazy_class_property(name, type, default)
      @@{{name.id}} : {{type}}? = nil

      def self.{{name.id}} : {{type}}
        value = @@{{name.id}}
        return value unless value.nil?
        default_value = {{default}}
        @@{{name.id}} = default_value
        default_value
      end

      def self.{{name.id}}=(value : {{type}}) : {{type}}
        @@{{name.id}} = value
        value
      end
    end

    lazy_class_property code_length, Int32, 6
    lazy_class_property expires_in, Time::Span, 10.minutes
    lazy_class_property max_attempts, Int32, 5
    lazy_class_property resend_cooldown, Time::Span, 60.seconds
    lazy_class_property phone_limit, Int32, 5
    lazy_class_property phone_period, Time::Span, 1.hour
    lazy_class_property ip_limit, Int32, 20
    lazy_class_property ip_period, Time::Span, 1.hour
    lazy_class_property verify_ip_limit, Int32, 50
    lazy_class_property verify_ip_period, Time::Span, 1.hour
    lazy_class_property verify_phone_limit, Int32, 20
    lazy_class_property verify_phone_period, Time::Span, 1.hour

    # Create `saci_otp_codes` on first use. Set to `false` in production
    # after applying the migration from `saci generate otp`; operations on
    # a missing table then raise `OTP::MissingTableError`.
    lazy_class_property auto_create_table, Bool, true

    # Message text; `%{code}`, `%{minutes}` and `%{purpose}` are replaced.
    lazy_class_property message, String, "Your verification code is %{code}"

    # Turns user input into the canonical number used for storage, limits
    # and delivery. The default keeps digits and a leading `+`.
    @@normalize_phone : Proc(String, String)? = nil

    def self.normalize_phone : Proc(String, String)
      @@normalize_phone ||= ->(value : String) {
        digits = value.gsub(/\D/, "")
        value.strip.starts_with?('+') ? "+#{digits}" : digits
      }
    end

    def self.normalize_phone=(value : Proc(String, String)) : Proc(String, String)
      @@normalize_phone = value
      value
    end

    # Database for the codes table (default: the primary database).
    class_property database : DB::Database? = nil

    @@schema_ready : Array(DB::Database | DB::Connection)? = nil
    @@schema_mutex = Mutex.new

    private def self.schema_ready_list : Array(DB::Database | DB::Connection)
      @@schema_ready ||= [] of DB::Database | DB::Connection
    end

    # Sends a new code to `to` unless the previous one is still in its
    # cooldown or a throttle limit is hit. `ip` should be the client
    # address (`Saci::Throttle.client_ip(context)`); without it only the
    # per-phone limit applies.
    def self.send_code(to : String, purpose : String | Symbol = "login", ip : String? = nil, channel : Symbol = :sms) : SendResult
      phone = normalized_phone!(to)
      purpose = purpose.to_s
      key = recipient_key(phone, purpose)
      db = target_db
      ad = Record.adapter_of(db)
      ensure_schema_once(db)
      now = Time.utc
      cooldown_ms = resend_cooldown.total_milliseconds.to_i64

      if sent_at = current_sent_at(db, ad, key)
        remaining = sent_at + cooldown_ms - now.to_unix_ms
        return SendResult.new(:cooldown, retry_after: seconds_ceil(remaining)) if remaining > 0
      end

      if address = ip
        if retry_after = Throttle.hit("otp:send:ip", address, limit: ip_limit, period: ip_period)
          return SendResult.new(:throttled, retry_after: retry_after)
        end
      end
      if retry_after = Throttle.hit("otp:send:phone", phone_key(phone), limit: phone_limit, period: phone_period)
        return SendResult.new(:throttled, retry_after: retry_after)
      end

      code = generate_code
      digest = code_digest(key, code)
      expires_at = now + expires_in
      unless store_code(db, ad, key, purpose, digest, now.to_unix_ms, expires_at.to_unix_ms, now.to_unix_ms - cooldown_ms)
        return SendResult.new(:cooldown, retry_after: seconds_ceil(cooldown_ms))
      end

      text = message
        .gsub("%{code}", code)
        .gsub("%{minutes}", expires_in.total_minutes.ceil.to_i.to_s)
        .gsub("%{purpose}", purpose)
      begin
        delivery.deliver(Message.new(to: phone, code: code, body: text, channel: channel, purpose: purpose, expires_at: expires_at))
      rescue ex
        exec(db, ad, "DELETE FROM #{q(TABLE, ad)} WHERE #{q("recipient_key", ad)} = ? AND #{q("code_digest", ad)} = ?", [key, digest] of Record::Value)
        raise ex
      end
      SendResult.new(:sent, expires_at: expires_at)
    end

    # Checks `code` for `to`. A right code is consumed (it works once); a
    # wrong one uses up an attempt.
    def self.verify(to : String, code : String, purpose : String | Symbol = "login", ip : String? = nil) : VerifyResult
      phone = normalized_phone!(to)
      purpose = purpose.to_s
      key = recipient_key(phone, purpose)
      db = target_db
      ad = Record.adapter_of(db)
      ensure_schema_once(db)

      if address = ip
        if retry_after = Throttle.hit("otp:verify:ip", address, limit: verify_ip_limit, period: verify_ip_period)
          return VerifyResult.new(:throttled, retry_after: retry_after)
        end
      end
      if retry_after = Throttle.hit("otp:verify:phone", phone_key(phone), limit: verify_phone_limit, period: verify_phone_period)
        return VerifyResult.new(:throttled, retry_after: retry_after)
      end

      row = load_row(db, ad, key)
      return VerifyResult.new(:not_found) unless row
      stored_digest, attempts, expires_at = row
      if expires_at <= Time.utc.to_unix_ms
        exec(db, ad, "DELETE FROM #{q(TABLE, ad)} WHERE #{q("recipient_key", ad)} = ? AND #{q("code_digest", ad)} = ?", [key, stored_digest] of Record::Value)
        return VerifyResult.new(:expired)
      end
      return VerifyResult.new(:too_many_attempts, attempts_left: 0) if attempts >= max_attempts

      claimed = exec(db, ad,
        "UPDATE #{q(TABLE, ad)} SET #{q("attempts", ad)} = #{q("attempts", ad)} + 1 " \
        "WHERE #{q("recipient_key", ad)} = ? AND #{q("code_digest", ad)} = ? AND #{q("attempts", ad)} < ?",
        [key, stored_digest, max_attempts.to_i64] of Record::Value).rows_affected
      if claimed == 0
        current = load_row(db, ad, key)
        return VerifyResult.new(:not_found) unless current && current[0] == stored_digest
        return VerifyResult.new(:too_many_attempts, attempts_left: 0)
      end

      candidate = code_digest(key, code.gsub(/[\s-]/, ""))
      if ::Crypto::Subtle.constant_time_compare(candidate, stored_digest)
        consumed = exec(db, ad,
          "DELETE FROM #{q(TABLE, ad)} WHERE #{q("recipient_key", ad)} = ? AND #{q("code_digest", ad)} = ?",
          [key, stored_digest] of Record::Value).rows_affected
        return consumed > 0 ? VerifyResult.new(:verified) : VerifyResult.new(:not_found)
      end
      left = max_attempts - (attempts + 1)
      VerifyResult.new(:invalid, attempts_left: left < 0 ? 0 : left)
    end

    # True while a code for `to` and `purpose` can still be verified.
    def self.pending?(to : String, purpose : String | Symbol = "login") : Bool
      key = recipient_key(normalized_phone!(to), purpose.to_s)
      db = target_db
      ad = Record.adapter_of(db)
      ensure_schema_once(db)
      row = load_row(db, ad, key)
      !row.nil? && row[2] > Time.utc.to_unix_ms && row[1] < max_attempts
    end

    # Deletes expired codes. Returns the number of rows removed.
    def self.prune(now : Time = Time.utc) : Int64
      db = target_db
      ad = Record.adapter_of(db)
      ensure_schema_once(db)
      exec(db, ad, "DELETE FROM #{q(TABLE, ad)} WHERE #{q("expires_at", ad)} <= ?", [now.to_unix_ms] of Record::Value).rows_affected
    end

    # Creates the codes table. Rerunnable; matches the columns of
    # `create_table` (VARCHAR(64) keys and digest).
    def self.ensure_schema!(db : DB::Database | DB::Connection = target_db) : Nil
      ad = Record.adapter_of(db)
      big = Record.db_type(:bigint, ad)
      exec(db, ad, <<-SQL)
        CREATE TABLE IF NOT EXISTS #{q(TABLE, ad)} (
          #{q("recipient_key", ad)} VARCHAR(64) NOT NULL PRIMARY KEY,
          #{q("purpose", ad)} VARCHAR(255) NOT NULL,
          #{q("code_digest", ad)} VARCHAR(64) NOT NULL,
          #{q("attempts", ad)} #{big} NOT NULL DEFAULT 0,
          #{q("sent_at", ad)} #{big} NOT NULL,
          #{q("expires_at", ad)} #{big} NOT NULL
        )
        SQL
      index = q("idx_#{TABLE}_expires_at", ad)
      begin
        if ad == :mysql
          exec(db, ad, "CREATE INDEX #{index} ON #{q(TABLE, ad)} (#{q("expires_at", ad)})")
        else
          exec(db, ad, "CREATE INDEX IF NOT EXISTS #{index} ON #{q(TABLE, ad)} (#{q("expires_at", ad)})")
        end
      rescue
      end
      @@schema_mutex.synchronize { ready = schema_ready_list; ready << db unless ready.any?(&.same?(db)) }
    end

    # Migration helper (rerunnable by default; pass `if_not_exists: false`
    # for a strict create):
    #
    # ```
    # class CreateSaciOtpCodes < Saci::Record::Migration
    #   def change
    #     Saci::OTP.create_table(self)
    #   end
    # end
    # ```
    def self.create_table(migration : Record::Migration, if_not_exists : Bool = true) : Nil
      migration.create_table(TABLE, id: false, if_not_exists: if_not_exists) do |t|
        t.column :recipient_key, :string, null: false, primary_key: true, sql_type: "VARCHAR(64)"
        t.string :purpose, null: false
        t.column :code_digest, :string, null: false, sql_type: "VARCHAR(64)"
        t.bigint :attempts, null: false, default: 0_i64
        t.bigint :sent_at, null: false
        t.bigint :expires_at, null: false
      end
      migration.add_index(TABLE, "expires_at", name: "idx_#{TABLE}_expires_at", if_not_exists: if_not_exists)
    end

    def self.target_db : DB::Database | DB::Connection
      if db = database
        return db
      end
      connection = Record.connection
      if connection.is_a?(DB::Connection)
        Record.tx_database_for(connection) || Record.database(Record.current_database_name)
      else
        connection
      end
    end

    private def self.ensure_schema_once(db) : Nil
      return if @@schema_mutex.synchronize { schema_ready_list.any?(&.same?(db)) }
      if auto_create_table
        ensure_schema!(db)
        return
      end
      unless Record.table_exists?(TABLE, db)
        raise MissingTableError.new(
          "Saci::OTP table #{TABLE} does not exist. Run `saci generate otp` and apply the migration, " \
          "or set Saci::OTP.auto_create_table = true."
        )
      end
      @@schema_mutex.synchronize { ready = schema_ready_list; ready << db unless ready.any?(&.same?(db)) }
    end

    private def self.normalized_phone!(value : String) : String
      phone = normalize_phone.call(value)
      raise ArgumentError.new("OTP recipient is blank") if phone.empty? || phone == "+"
      phone
    end

    private def self.generate_code : String
      length = code_length
      raise ArgumentError.new("OTP code_length must be between 4 and 12") unless 4 <= length <= 12
      Random::Secure.rand(10_i64 ** length).to_s.rjust(length, '0')
    end

    private def self.hmac(data : String) : String
      OpenSSL::HMAC.hexdigest(:sha256, Secrets.encrypted_key("saci-otp"), data)
    end

    private def self.recipient_key(phone : String, purpose : String) : String
      hmac("recipient:#{purpose}:#{phone}")
    end

    private def self.phone_key(phone : String) : String
      hmac("phone:#{phone}")
    end

    private def self.code_digest(key : String, code : String) : String
      hmac("code:#{key}:#{code}")
    end

    private def self.seconds_ceil(ms : Int64) : Int32
      seconds = (ms + 999) // 1000
      seconds < 1 ? 1 : seconds.to_i32
    end

    private def self.current_sent_at(db, ad : Symbol, key : String) : Int64?
      value = db.scalar(Record.apply_placeholders(
        "SELECT #{q("sent_at", ad)} FROM #{q(TABLE, ad)} WHERE #{q("recipient_key", ad)} = ?", ad),
        args: [key] of Record::Value)
      value.is_a?(Int) ? value.to_i64 : nil
    rescue DB::NoResultsError
      nil
    end

    private def self.load_row(db, ad : Symbol, key : String) : Tuple(String, Int32, Int64)?
      found = nil
      db.query(Record.apply_placeholders(
        "SELECT #{q("code_digest", ad)}, #{q("attempts", ad)}, #{q("expires_at", ad)} " \
        "FROM #{q(TABLE, ad)} WHERE #{q("recipient_key", ad)} = ?", ad),
        args: [key] of Record::Value) do |rs|
        rs.each do
          found = {rs.read(String), rs.read(Int64).to_i32, rs.read(Int64)}
        end
      end
      found
    end

    private def self.store_code(db, ad : Symbol, key : String, purpose : String, digest : String,
                                sent_at : Int64, expires_at : Int64, cutoff : Int64) : Bool
      t = q(TABLE, ad)
      cols = {"recipient_key", "purpose", "code_digest", "attempts", "sent_at", "expires_at"}.map { |c| q(c, ad) }.join(", ")
      args = [key, purpose, digest, sent_at, expires_at, cutoff] of Record::Value
      sql = if ad == :mysql
              s = q("sent_at", ad)
              cond = "#{s} <= ?"
              "INSERT INTO #{t} (#{cols}) VALUES (?, ?, ?, 0, ?, ?) " \
              "ON DUPLICATE KEY UPDATE " \
              "#{q("code_digest", ad)} = IF(#{cond}, VALUES(#{q("code_digest", ad)}), #{q("code_digest", ad)}), " \
              "#{q("purpose", ad)} = IF(#{cond}, VALUES(#{q("purpose", ad)}), #{q("purpose", ad)}), " \
              "#{q("attempts", ad)} = IF(#{cond}, 0, #{q("attempts", ad)}), " \
              "#{q("expires_at", ad)} = IF(#{cond}, VALUES(#{q("expires_at", ad)}), #{q("expires_at", ad)}), " \
              "#{s} = IF(#{cond}, VALUES(#{s}), #{s})"
            else
              "INSERT INTO #{t} (#{cols}) VALUES (?, ?, ?, 0, ?, ?) " \
              "ON CONFLICT (#{q("recipient_key", ad)}) DO UPDATE SET " \
              "#{q("purpose", ad)} = excluded.#{q("purpose", ad)}, " \
              "#{q("code_digest", ad)} = excluded.#{q("code_digest", ad)}, " \
              "#{q("attempts", ad)} = 0, " \
              "#{q("sent_at", ad)} = excluded.#{q("sent_at", ad)}, " \
              "#{q("expires_at", ad)} = excluded.#{q("expires_at", ad)} " \
              "WHERE #{t}.#{q("sent_at", ad)} <= ?"
            end
      args = [key, purpose, digest, sent_at, expires_at, cutoff, cutoff, cutoff, cutoff, cutoff] of Record::Value if ad == :mysql
      exec(db, ad, sql, args).rows_affected > 0
    end

    private def self.exec(db, ad : Symbol, sql : String, args : Array(Record::Value) = [] of Record::Value) : DB::ExecResult
      db.exec(Record.apply_placeholders(sql, ad), args: args)
    end

    private def self.q(name : String, ad : Symbol) : String
      Record.quote(name, ad)
    end
  end
end
