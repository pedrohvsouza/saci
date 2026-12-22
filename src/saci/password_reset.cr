require "json"
require "openssl/hmac"
require "crypto/subtle"

require "./secrets"

module Saci
  module Record
    # Helpers behind `generates_token_for`: stateless signed tokens. The
    # payload carries class/id, purpose, optional expiry, nonce and a
    # fingerprint of the block value, never the value itself; changing the
    # block value invalidates previously issued tokens.
    module TokenFor
      VERSION = 1

      # A generator registered by `generates_token_for`; procs are typed
      # against `Record::Base` and the matcher covers subclasses.
      struct Generator
        getter owner : String
        getter purpose : String
        getter expires_in : Time::Span?
        getter value : Proc(Record::Base, String)
        getter matcher : Proc(Record::Base, Bool)

        def initialize(@owner : String, @purpose : String, @expires_in : Time::Span?,
                       @value : Proc(Record::Base, String), @matcher : Proc(Record::Base, Bool))
        end
      end

      @@generators = [] of Generator
      @@mutex = Mutex.new

      def self.register(owner : String, purpose : String, expires_in : Time::Span?,
                        value : Proc(Record::Base, String),
                        matcher : Proc(Record::Base, Bool)) : Nil
        @@mutex.synchronize do
          @@generators << Generator.new(owner, purpose, expires_in, value, matcher)
        end
      end

      # Most recently registered matching generator wins, so a subclass can
      # override a purpose declared on its parent.
      def self.lookup(record : Record::Base, purpose : String) : Generator?
        @@mutex.synchronize do
          @@generators.reverse_each do |generator|
            if generator.purpose == purpose && generator.matcher.call(record)
              return generator
            end
          end
        end
        nil
      end

      # Opaque, purpose/class-separated fingerprint of the block value.
      def self.fingerprint(class_name : String, purpose : String, value : String) : String
        OpenSSL::HMAC.hexdigest(
          :sha256,
          Secrets.secret_key_base,
          "saci-token-for-v#{VERSION}/#{class_name}/#{purpose}/#{value}"
        )
      end

      def self.secure_compare(expected : String, actual : String?) : Bool
        return false if actual.nil? || actual.bytesize != expected.bytesize
        ::Crypto::Subtle.constant_time_compare(expected, actual)
      end
    end
  end

  class Record::Base
    # Generates a signed, purpose-scoped token for this persisted record.
    # The HMAC covers class, purpose, expiry and the generator block value's
    # fingerprint (never the raw value).
    def generate_token_for(purpose : String | Symbol) : String
      pur = purpose.to_s
      pk = self.class.__saci_primary_key
      id_val = __saci_get_attr(pk)
      if id_val.nil?
        raise RecordNotSaved.new("Cannot generate a token for an unpersisted #{self.class} (primary key is nil)")
      end

      generator = Record::TokenFor.lookup(self, pur)
      if generator.nil?
        raise ArgumentError.new("No token generator for purpose #{pur.inspect} on #{self.class}")
      end

      value = generator.value.call(self)
      expires_in = generator.expires_in
      fingerprint = Record::TokenFor.fingerprint(self.class.name, pur, value)

      io = IO::Memory.new
      JSON.build(io) do |json|
        json.object do
          json.field "v", Record::TokenFor::VERSION
          json.field "cls", self.class.name
          json.field "id", id_val.to_s
          json.field "pur", pur
          json.field "fp", fingerprint
          json.field("exp", (Time.utc + expires_in).to_unix) if expires_in
          # Nonce makes tokens non-deterministic; it is covered by the MAC.
          json.field "nonce", Saci::Record.secure_token(12)
        end
      end
      Secrets.sign(io.to_s)
    end

    # Finds the record a token was generated for, or nil. Verifies signature,
    # class, purpose, expiry, row existence and block-value fingerprint.
    def self.find_by_token_for(purpose : String | Symbol, token : String, now : Time = Time.utc) : self?
      pur = purpose.to_s
      raw = Secrets.verify_signed(token)
      return nil if raw.nil?
      obj = JSON.parse(raw)
      return nil unless obj.as_h?
      return nil unless obj["v"]?.try(&.as_i?) == TokenFor::VERSION
      return nil unless obj["cls"]?.try(&.as_s?) == self.name
      return nil unless obj["pur"]?.try(&.as_s?) == pur

      if exp_raw = obj["exp"]?
        exp = case raw_exp = exp_raw.raw
              when Int   then raw_exp.to_i64
              when Float then raw_exp.to_i64
              else            nil
              end
        return nil if exp.nil? || now.to_unix > exp
      end

      id_str = obj["id"]?.try(&.as_s?)
      return nil if id_str.nil?
      id_val = __saci_pk_from_string(id_str)
      return nil if id_val.nil?

      record = find(id_val)
      fingerprint = obj["fp"]?.try(&.as_s?)
      return nil unless record.__saci_token_for_matches?(pur, fingerprint)
      record
    rescue RecordNotFound
      nil
    rescue
      nil
    end

    # Like `find_by_token_for`, but raises `RecordNotFound` with a generic
    # message so callers cannot distinguish expired from forged tokens.
    def self.find_by_token_for!(purpose : String | Symbol, token : String, now : Time = Time.utc) : self
      find_by_token_for(purpose, token, now) ||
        raise RecordNotFound.new("Couldn't find #{self.name} for token purpose #{purpose}")
    end

    def __saci_token_for_matches?(purpose : String, fingerprint : String?) : Bool
      generator = Record::TokenFor.lookup(self, purpose)
      return false if generator.nil?
      value = generator.value.call(self)
      expected = Record::TokenFor.fingerprint(self.class.name, purpose, value)
      Record::TokenFor.secure_compare(expected, fingerprint)
    end

    # ```
    # class User < ApplicationRecord
    #   column password_digest : String
    #   has_secure_password
    #   generates_token_for :password_reset, expires_in: 15.minutes do |user|
    #     user.password_salt
    #   end
    # end
    # ```
    #
    # The block value is hashed, never embedded; rotate it to invalidate every
    # outstanding token. The purpose is MAC-protected. `purpose` must be a
    # symbol literal; `expires_in` is optional. Generators on a parent class
    # also apply to subclasses.
    macro generates_token_for(purpose, expires_in = nil, &block)
      {% unless purpose.is_a?(SymbolLiteral) %}
        {% raise "generates_token_for purpose must be a symbol literal, e.g. :password_reset" %}
      {% end %}
      {% if block.args.size > 1 %}
        {% raise "generates_token_for block takes zero or one argument (the record)" %}
      {% end %}

      Saci::Record::TokenFor.register(
        owner: {{@type.name.stringify}},
        purpose: {{purpose.id.stringify}},
        expires_in: {{expires_in || nil}},
        value: ->(record : Saci::Record::Base) do
          %typed = record.as({{@type}})
          {% if block.args.size == 1 %}
            {{block.args[0]}} = %typed
          {% end %}
          ({{block.body}}).to_s
        end,
        matcher: ->(record : Saci::Record::Base) { record.is_a?({{@type}}) }
      )
    end

    # Convenience declaration for password reset: hashes the record's bcrypt
    # salt, so tokens stop working when the password changes.
    # Expires in 15 minutes by default.
    macro generates_password_reset_token(expires_in = 15.minutes)
      generates_token_for :password_reset, expires_in: {{expires_in}} do |record|
        record.password_salt
      end
    end

    # Bcrypt salt half of `password_digest`; changes with the password so it
    # works as a token block value. Nil when no digest is present.
    def password_salt : String?
      digest = __saci_get_attr("password_digest").as?(String)
      return nil if digest.nil? || digest.empty?
      # bcrypt format: $<scheme>$<cost>$<22-char salt><31-char hash>
      parts = digest.split('$')
      salt = parts[3]?
      return nil if salt.nil? || salt.size < 22
      salt[0, 22]
    end

    # Digest stored in optional `reset_password_token` column by
    # `issue_password_reset_token!` (never plaintext); also declare
    # `reset_password_token_expires_at`.
    def reset_password_token : String?
      value = __saci_get_attr("reset_password_token")
      value.is_a?(String) ? value : nil
    end

    def reset_password_token_expires_at : Time?
      value = __saci_get_attr("reset_password_token_expires_at")
      value.is_a?(Time) ? value : nil
    end

    # Stateful reset token flow: stores an HMAC digest plus expiry and returns
    # the plaintext token once. Prefer `generates_token_for :password_reset`
    # for new code (no columns, automatic invalidation).
    def issue_password_reset_token!(expires_in : Time::Span = 15.minutes) : String
      token = Saci::Record.secure_token
      digest = Record::TokenFor.fingerprint(self.class.name, "stored_password_reset", token)
      unless __saci_set_attr("reset_password_token", digest)
        raise ArgumentError.new("#{self.class} needs a reset_password_token column for stored reset tokens")
      end
      __saci_set_attr("reset_password_token_expires_at", Time.utc + expires_in)
      save!
      token
    end

    # True when a stateful reset token is present and unexpired. When
    # *token* is supplied it is also compared (constant time) against the
    # stored digest.
    def password_reset_token_valid?(token : String? = nil, now : Time = Time.utc) : Bool
      stored = reset_password_token
      expiry = reset_password_token_expires_at
      return false if stored.nil? || stored.empty? || expiry.nil?
      return false if now > expiry
      return true if token.nil?
      expected = Record::TokenFor.fingerprint(self.class.name, "stored_password_reset", token)
      Record::TokenFor.secure_compare(expected, stored)
    end

    # Finds by the stateful reset token (hashes the submitted token, then
    # checks expiry). Returns nil for unknown/expired tokens.
    def self.find_by_reset_password_token(token : String, now : Time = Time.utc) : self?
      return nil unless __saci_column_names.any? { |(name, _)| name == "reset_password_token" }
      digest = Record::TokenFor.fingerprint(self.name, "stored_password_reset", token)
      record = where("reset_password_token = ?", digest).first
      return nil if record.nil?
      record.password_reset_token_valid?(token, now: now) ? record : nil
    rescue
      nil
    end

    # Sets a new password (with optional confirmation), clears the stateful
    # reset token and saves. Returns false on validation failure. Requires
    # `has_secure_password`.
    def reset_password(new_password : String, confirmation : String? = nil) : Bool
      unless __saci_set_attr("password", new_password)
        raise ArgumentError.new("#{self.class} must use has_secure_password to reset passwords")
      end
      # Always reset the virtual confirmation: a stale value from an earlier
      # failed attempt must not fail this save.
      __saci_set_attr("password_confirmation", confirmation)
      __saci_set_attr("reset_password_token", nil)
      __saci_set_attr("reset_password_token_expires_at", nil)
      save
    end

    # Like `reset_password`, raising `RecordInvalid` on failure.
    def reset_password!(new_password : String, confirmation : String? = nil) : Bool
      unless reset_password(new_password, confirmation)
        raise RecordInvalid.new(errors)
      end
      true
    end
  end
end
