require "base64"
require "json"
require "openssl/hmac"
require "crypto/subtle"

module Saci
  # Cookie configuration shared by every `CookieJar` (Rails
  # `config.action_dispatch.cookies_*` equivalent).
  #
  # ```
  # Saci::Cookies.serializer = :json          # default (:json / :hybrid)
  # Saci::Cookies.same_site_protection = :lax # default for plain cookies
  # Saci::Cookies.rotations = [old_secret]    # previous SECRET_KEY_BASEs
  # Saci::Cookies.max_value_bytes = 4096
  # ```
  #
  # Serializers:
  # * `:json` — values are JSON strings, both readable and unambiguous.
  # * `:hybrid` — writes JSON but also reads legacy raw values (use while
  #   migrating an app that wrote cookies before the serializer existed).
  # * `:marshal` — **not supported**: Crystal has no `Marshal`, and accepting
  #   Ruby-marshalled payloads would create a deserialization gadget surface.
  #   Assigning it raises `ArgumentError`.
  #
  # Rotations are previous `SECRET_KEY_BASE` values. Signed and encrypted
  # cookies verify against the current secret first, then every rotation;
  # when an old secret is used the jar rewrites the cookie with the current
  # secret (Rails' rotate-on-read behavior, next write uses the new secret).
  module Cookies
    MAX_VALUE_BYTES   = 4096
    DEFAULT_PURPOSE   = "cookie"
    SERIALIZERS       = [:json, :hybrid]
    UNSUPPORTED       = [:marshal]
    PURPOSE_SEPARATOR = "\u0000"

    @@mutex = Mutex.new
    @@serializer : Symbol = :json
    @@same_site_protection : Symbol? = :lax
    @@rotations = [] of String
    @@max_value_bytes : Int32 = MAX_VALUE_BYTES

    def self.serializer : Symbol
      @@mutex.synchronize { @@serializer }
    end

    def self.serializer=(mode : Symbol) : Nil
      normalized = normalize_serializer(mode)
      @@mutex.synchronize { @@serializer = normalized }
    end

    def self.serializer=(mode : String) : Nil
      self.serializer = normalize_serializer(mode)
    end

    # `nil` emits no SameSite attribute; `:lax`/`:strict`/`:none` otherwise.
    def self.same_site_protection : Symbol?
      @@mutex.synchronize { @@same_site_protection }
    end

    def self.same_site_protection=(value : Symbol?) : Nil
      validate_same_site!(value)
      @@mutex.synchronize { @@same_site_protection = value }
    end

    # Rails-style alias (`config.action_dispatch.cookies_same_site_protection`).
    def self.cookies_same_site_protection : Symbol?
      same_site_protection
    end

    def self.cookies_same_site_protection=(value : Symbol?) : Nil
      self.same_site_protection = value
    end

    # Previous secrets, oldest or newest first (order is irrelevant — all are
    # tried after the current secret).
    def self.rotations : Array(String)
      @@mutex.synchronize { @@rotations.dup }
    end

    def self.rotations=(values : Array(String)) : Nil
      @@mutex.synchronize { @@rotations = values.reject(&.empty?).dup }
    end

    # Rails-style alias (`config.action_dispatch.cookies_rotations`).
    def self.cookies_rotations : Array(String)
      rotations
    end

    def self.cookies_rotations=(values : Array(String)) : Nil
      self.rotations = values
    end

    def self.max_value_bytes : Int32
      @@mutex.synchronize { @@max_value_bytes }
    end

    def self.max_value_bytes=(value : Int32) : Nil
      raise ArgumentError.new("Cookies.max_value_bytes must be positive") if value < 1
      @@mutex.synchronize { @@max_value_bytes = value }
    end

    def self.reset! : Nil
      @@mutex.synchronize do
        @@serializer = :json
        @@same_site_protection = :lax
        @@rotations = [] of String
        @@max_value_bytes = MAX_VALUE_BYTES
      end
    end

    def self.normalize_serializer(mode : Symbol | String) : Symbol
      case mode
      when Symbol
        return mode if SERIALIZERS.includes?(mode)
        if UNSUPPORTED.includes?(mode)
          raise ArgumentError.new(
            "Cookie serializer #{mode.inspect} is not supported: Crystal has no Marshal. " \
            "Use :json (default) or :hybrid (JSON writes, legacy raw reads).")
        end
      when String
        case mode.downcase
        when "json"   then return :json
        when "hybrid" then return :hybrid
        when "marshal"
          raise ArgumentError.new(
            "Cookie serializer :marshal is not supported: Crystal has no Marshal. " \
            "Use :json (default) or :hybrid (JSON writes, legacy raw reads).")
        end
      end
      raise ArgumentError.new("Unknown cookie serializer #{mode.inspect} (expected :json or :hybrid)")
    end

    # `:marshal` is documented as unsupported; this helper makes that
    # explicit for callers that accept a serializer from configuration.
    def self.serializer_supported?(mode : Symbol | String) : Bool
      normalize_serializer(mode)
      true
    rescue ArgumentError
      false
    end

    def self.serialize(value : String, mode : Symbol) : String
      case normalize_serializer(mode)
      when :json, :hybrid then json_string(value)
      else                     raise "unreachable cookie serializer"
      end
    end

    def self.deserialize(raw : String, mode : Symbol) : String?
      case normalize_serializer(mode)
      when :json
        parse_json_string(raw)
      when :hybrid
        parse_json_string(raw) || raw
      else
        nil
      end
    end

    private def self.json_string(value : String) : String
      value.each_byte do |byte|
        return value.to_json if byte == '"'.ord || byte == '\\'.ord || byte < 0x20 || byte >= 0x7f
      end
      String.build(value.bytesize + 2) do |io|
        io << '"' << value << '"'
      end
    end

    private def self.parse_json_string(raw : String) : String?
      size = raw.bytesize
      if size >= 2 && raw.byte_at(0) == '"'.ord.to_u8 && raw.byte_at(size - 1) == '"'.ord.to_u8
        index = 1
        simple = true
        while index < size - 1
          byte = raw.byte_at(index)
          if byte == '"'.ord.to_u8 || byte == '\\'.ord.to_u8 || byte < 0x20 || byte >= 0x7f
            simple = false
            break
          end
          index += 1
        end
        return raw.byte_slice(1, size - 2) if simple
      end
      JSON.parse(raw).as_s?
    rescue
      nil
    end

    # Purpose scoping for signatures. The default `"cookie"` purpose keeps
    # the historical unscoped signature so previously issued signed cookies
    # remain readable; named purposes are scoped.
    private def self.scoped_payload(payload : String, purpose : String) : String
      purpose == DEFAULT_PURPOSE ? payload : "#{purpose}#{PURPOSE_SEPARATOR}#{payload}"
    end

    private def self.unscoped_payload(payload : String, purpose : String) : String?
      return payload if purpose == DEFAULT_PURPOSE
      prefix = "#{purpose}#{PURPOSE_SEPARATOR}"
      return nil unless payload.starts_with?(prefix)
      payload[prefix.bytesize..]
    end

    def self.sign(payload : String, purpose : String = DEFAULT_PURPOSE) : String
      sign_with_secret(payload, Secrets.secret_key_base, purpose)
    end

    # Exposed for rotation migrations/tests: signs `payload` with an
    # arbitrary previous secret using the same wire format as `Secrets.sign`.
    def self.sign_with_secret(payload : String, secret : String, purpose : String = DEFAULT_PURPOSE) : String
      scoped = scoped_payload(payload, purpose)
      encoded_size = (scoped.bytesize * 4 + 2) // 3
      String.build(encoded_size + 66) do |io|
        Secrets.append_base64url(io, scoped.to_slice)
        encoded = Slice.new(io.buffer, io.bytesize)
        Secrets.hmac_sha256(secret, encoded) do |digest|
          io << "--"
          Secrets.append_hex(io, digest)
        end
      end
    end

    private def self.constant_time_hex_match?(digest : Bytes, signature : Bytes) : Bool
      return false unless signature.size == digest.size * 2
      diff = 0_u8
      index = 0
      digest.each do |byte|
        high = byte >> 4
        low = byte & 0x0f
        diff |= hex_nibble(high) ^ signature[index]
        diff |= hex_nibble(low) ^ signature[index + 1]
        index += 2
      end
      ::Crypto::Subtle.constant_time_byte_eq(diff, 0) == 1
    end

    private def self.hex_nibble(value : UInt8) : UInt8
      value < 10 ? (48_u8 + value) : (87_u8 + value)
    end

    # Verifies with the current secret, then rotations. Returns the payload
    # plus whether an old secret was used (so jars can rotate on read).
    def self.verify_signed_with_rotation(raw : String, purpose : String = DEFAULT_PURPOSE) : Tuple(String, Bool)?
      if payload = verify_signed_with_secret(raw, Secrets.secret_key_base, purpose)
        return {payload, false}
      end
      if secrets = rotation_secrets
        secrets.each do |secret|
          if payload = verify_signed_with_secret(raw, secret, purpose)
            return {payload, true}
          end
        end
      end
      nil
    end

    private def self.rotation_secrets : Array(String)?
      @@mutex.synchronize { @@rotations.empty? ? nil : @@rotations.dup }
    end

    def self.verify_signed(raw : String, purpose : String = DEFAULT_PURPOSE) : String?
      verify_signed_with_rotation(raw, purpose).try(&.[0])
    end

    # Returns the payload when `raw` was signed with `secret`, else nil.
    def self.verify_signed_with_secret(raw : String, secret : String, purpose : String = DEFAULT_PURPOSE) : String?
      # Signature is fixed-width SHA256 hex; split from the right so "--"
      # inside the payload encoding cannot confuse parsing.
      size = raw.bytesize
      return nil if size < 67
      bytes = raw.to_slice
      return nil unless bytes[size - 66] == '-'.ord.to_u8 && bytes[size - 65] == '-'.ord.to_u8
      encoded = bytes[0, size - 66]
      valid = false
      Secrets.hmac_sha256(secret, encoded) do |digest|
        valid = constant_time_hex_match?(digest, bytes[size - 64, 64])
      end
      return nil unless valid
      unscoped_payload(Base64.decode_string(encoded), purpose)
    rescue
      nil
    end

    # Derives the same 32-byte purpose key as `Secrets.encrypted_key`, but
    # for a rotation secret.
    def self.derive_key(secret : String, purpose : String = DEFAULT_PURPOSE) : Bytes
      OpenSSL::HMAC.digest(:sha256, secret, "saci-encrypted-v1/#{purpose}")
    end

    def self.encrypt(payload : String, purpose : String = DEFAULT_PURPOSE) : String
      MessageEncryptor.encrypt_and_sign(Secrets.encrypted_key(purpose), payload.to_slice)
    end

    def self.encrypt_with_secret(payload : String, secret : String, purpose : String = DEFAULT_PURPOSE) : String
      MessageEncryptor.encrypt_and_sign(derive_key(secret, purpose), payload.to_slice)
    end

    # Ciphertexts already verified with the current key, and their
    # plaintext: a browser sends the same session cookie on every request,
    # and each AES-GCM open costs a full OpenSSL cipher setup. Only exact
    # ciphertexts that decrypted under the key in use are served from here
    # (the key is part of the entry, so a new secret misses), and only for
    # the primary secret.
    DECRYPTED_CACHE_SIZE = 8192
    DECRYPTED_SHARDS     =   64

    private class DecryptedShard
      getter entries : Hash({String, String}, {Bytes, String})

      def initialize(@entries : Hash({String, String}, {Bytes, String}) = {} of {String, String} => {Bytes, String})
      end
    end

    private class DecryptedShardSlot
      def initialize
        @shard = Atomic(DecryptedShard).new(DecryptedShard.new)
      end

      def get(ordering : Atomic::Ordering) : DecryptedShard
        @shard.get(ordering)
      end

      def set(shard : DecryptedShard) : Nil
        @shard.set(shard, :release)
      end
    end

    @@decrypted_shards = Array(DecryptedShardSlot).new(DECRYPTED_SHARDS) { DecryptedShardSlot.new }
    @@decrypted_write_mutex = Mutex.new
    @@decrypted_size = 0

    private def self.decrypted_shard_index(cache_key : {String, String}) : Int32
      raw = cache_key[1]
      raw.empty? ? 0 : (raw.byte_at(0).to_i32 & (DECRYPTED_SHARDS - 1))
    end

    def self.decrypt_with_rotation(raw : String, purpose : String = DEFAULT_PURPOSE) : Tuple(String, Bool)?
      key = Secrets.encrypted_key(purpose)
      cache_key = {purpose, raw}
      shard = @@decrypted_shards[decrypted_shard_index(cache_key)].get(:acquire)
      if hit = shard.entries[cache_key]?
        return {hit[1], false} if hit[0] == key
      end
      begin
        plaintext = String.new(MessageEncryptor.decrypt_and_verify(key, raw))
        @@decrypted_write_mutex.synchronize do
          if @@decrypted_size >= DECRYPTED_CACHE_SIZE
            DECRYPTED_SHARDS.times do |i|
              @@decrypted_shards[i].set(DecryptedShard.new)
            end
            @@decrypted_size = 0
          end
          index = decrypted_shard_index(cache_key)
          shard_slot = @@decrypted_shards[index]
          current = shard_slot.get(:relaxed)
          entries = current.entries.dup
          @@decrypted_size += 1 unless entries.has_key?(cache_key)
          entries[cache_key] = {key, plaintext}
          shard_slot.set(DecryptedShard.new(entries))
        end
        return {plaintext, false}
      rescue
      end
      if secrets = rotation_secrets
        secrets.each do |secret|
          begin
            return {String.new(MessageEncryptor.decrypt_and_verify(derive_key(secret, purpose), raw)), true}
          rescue
          end
        end
      end
      nil
    end

    def self.decrypt(raw : String, purpose : String = DEFAULT_PURPOSE) : String?
      decrypt_with_rotation(raw, purpose).try(&.[0])
    end

    private def self.validate_same_site!(value : Symbol?) : Nil
      return if value.nil?
      unless {:lax, :strict, :none}.includes?(value)
        raise ArgumentError.new("Unknown SameSite #{value.inspect} (expected :lax, :strict, :none or nil)")
      end
    end

    # Looks up *name* in the request's `Cookie` header(s) without building
    # `HTTP::Cookie` objects for every cookie on the request. A later
    # duplicate wins, matching `HTTP::Cookies` assignment semantics.
    # :nodoc:
    def self.cookie_header_value(request : HTTP::Request, name : String) : String?
      headers = request.headers.get?("Cookie")
      return nil unless headers
      name_bytes = name.to_slice
      found_header : String? = nil
      found_start = 0
      found_end = 0
      headers.each do |header|
        bytes = header.to_slice
        size = bytes.size
        i = 0
        while i < size
          while i < size && (bytes[i] == 32_u8 || bytes[i] == 9_u8 || bytes[i] == 59_u8)
            i += 1
          end
          break if i >= size
          name_start = i
          while i < size && bytes[i] != 61_u8 && bytes[i] != 59_u8
            i += 1
          end
          name_end = trim_cookie_space_end(bytes, name_start, i)
          matched = cookie_name_matches?(bytes, name_start, name_end, name_bytes)
          if i < size && bytes[i] == 61_u8
            i += 1
            while i < size && (bytes[i] == 32_u8 || bytes[i] == 9_u8)
              i += 1
            end
            if matched
              value_start = i
              if i < size && bytes[i] == 34_u8
                i += 1
                value_start = i
                while i < size && bytes[i] != 34_u8 && bytes[i] != 59_u8
                  i += 1
                end
                if i < size && bytes[i] == 34_u8
                  found_header = header
                  found_start = value_start
                  found_end = i
                  i += 1
                end
                while i < size && bytes[i] != 59_u8
                  i += 1
                end
              else
                while i < size && bytes[i] != 59_u8
                  i += 1
                end
                found_header = header
                found_start = value_start
                found_end = trim_cookie_space_end(bytes, value_start, i)
              end
            else
              while i < size && bytes[i] != 59_u8
                i += 1
              end
            end
          else
            while i < size && bytes[i] != 59_u8
              i += 1
            end
          end
        end
      end
      if header = found_header
        header.byte_slice(found_start, found_end - found_start)
      end
    end

    private def self.trim_cookie_space_end(bytes : Bytes, start : Int32, finish : Int32) : Int32
      while finish > start && (bytes[finish - 1] == 32_u8 || bytes[finish - 1] == 9_u8)
        finish -= 1
      end
      finish
    end

    private def self.cookie_name_matches?(bytes : Bytes, start : Int32, finish : Int32, name : Bytes) : Bool
      return false unless finish - start == name.size
      i = 0
      while i < name.size
        return false if bytes[start + i] != name[i]
        i += 1
      end
      true
    end
  end

  # Rails-like cookie jar, exposed as `cookies` in controllers.
  #
  # ```
  # cookies[:theme] = "dark"
  # cookies.write(:theme, "dark", expires: 30.days, secure: true)
  # cookies.signed[:user_id] = user.id.to_s
  # cookies.signed(purpose: "remember", serializer: :hybrid)[:token] = "abc"
  # cookies.encrypted[:token] = "secret-value"
  # cookies.permanent[:ref] = "campaign"
  # cookies.delete(:theme)
  # ```
  class CookieJar
    def initialize(@request : HTTP::Request, @response : HTTP::Server::Response)
    end

    def [](name : String | Symbol) : String?
      Cookies.cookie_header_value(@request, name.to_s)
    end

    def []=(name : String | Symbol, value : String) : Nil
      write(name, value)
    end

    # `samesite: nil` uses `Cookies.same_site_protection` (default `:lax`);
    # pass `:strict` / `:none` to override for a single cookie.
    def write(name : String | Symbol, value : String, expires : Time? = nil, path : String = "/", domain : String? = nil, secure : Bool = false, httponly : Bool = true, samesite : Symbol? = nil) : Nil
      limit = Cookies.max_value_bytes
      if value.bytesize > limit
        raise CookieOverflow.new(
          "Cookie #{name} value is #{value.bytesize} bytes; the configured maximum is #{limit} bytes. " \
          "Store less data, or move the payload to a server-side store (e.g. Saci::Session.store = Saci::SessionStore::CacheStore.new).")
      end
      same_site = samesite.nil? ? Cookies.same_site_protection : samesite
      cookie = HTTP::Cookie.new(name.to_s, value, path: path, expires: expires, domain: domain, secure: secure, http_only: httponly, samesite: same_site_value(same_site))
      @response.cookies << cookie
    end

    def delete(name : String | Symbol) : Nil
      cookie = HTTP::Cookie.new(name.to_s, "", path: "/", expires: Time.utc - 1.day)
      @response.cookies << cookie
    end

    def signed(purpose : String = Cookies::DEFAULT_PURPOSE, serializer : Symbol? = nil) : SignedJar
      SignedJar.new(self, purpose, serializer)
    end

    def encrypted(purpose : String = Cookies::DEFAULT_PURPOSE, serializer : Symbol? = nil) : EncryptedJar
      EncryptedJar.new(self, purpose, serializer)
    end

    # Twenty-year cookies (Rails `cookies.permanent`).
    def permanent : PermanentJar
      PermanentJar.new(self)
    end

    private def same_site_value(value : Symbol?) : HTTP::Cookie::SameSite?
      case value
      when nil     then nil
      when :lax    then HTTP::Cookie::SameSite::Lax
      when :strict then HTTP::Cookie::SameSite::Strict
      when :none   then HTTP::Cookie::SameSite::None
      else              raise ArgumentError.new("Unknown samesite #{value.inspect} (expected :lax, :strict or :none)")
      end
    end
  end

  # Plain cookies with a twenty-year expiry.
  struct PermanentJar
    TWENTY_YEARS = 20 * 365 * 24 * 60 * 60

    def initialize(@jar : CookieJar)
    end

    def [](name : String | Symbol) : String?
      @jar[name]
    end

    def []=(name : String | Symbol, value : String) : Nil
      @jar.write(name, value, expires: Time.utc + TWENTY_YEARS.seconds)
    end

    def delete(name : String | Symbol) : Nil
      @jar.delete(name)
    end
  end

  # HMAC-signed cookies (`cookies.signed`). Tampered values read as nil.
  # Values are serialized with `Cookies.serializer` unless `serializer:` is
  # passed. A `purpose:` scopes the signature so one jar cannot read values
  # from another.
  struct SignedJar
    def initialize(@jar : CookieJar, @purpose : String = Cookies::DEFAULT_PURPOSE, @serializer : Symbol? = nil)
    end

    def [](name : String | Symbol) : String?
      raw = @jar[name.to_s]
      return nil unless raw
      found = Cookies.verify_signed_with_rotation(raw, @purpose)
      return nil unless found
      value = Cookies.deserialize(found[0], serializer)
      rotate_on_read(name, value) if found[1] && value
      value
    end

    def []=(name : String | Symbol, value : String) : Nil
      @jar.write(name.to_s, Cookies.sign(Cookies.serialize(value, serializer), @purpose))
    end

    def delete(name : String | Symbol) : Nil
      @jar.delete(name)
    end

    private def serializer : Symbol
      Cookies.normalize_serializer(@serializer || Cookies.serializer)
    end

    private def rotate_on_read(name : String | Symbol, value : String) : Nil
      self[name] = value
    end
  end

  # AES-256-GCM encrypted cookies (`cookies.encrypted`). Values are opaque
  # to the client; tampered or undecryptable values read as nil. Keyed per
  # purpose (`"cookie"` by default), so session payloads never decrypt as
  # cookies. Old rotation secrets are accepted and the value is re-encrypted
  # with the current secret on read.
  struct EncryptedJar
    def initialize(@jar : CookieJar, @purpose : String = Cookies::DEFAULT_PURPOSE, @serializer : Symbol? = nil)
    end

    def [](name : String | Symbol) : String?
      raw = @jar[name.to_s]
      return nil unless raw
      found = Cookies.decrypt_with_rotation(raw, @purpose)
      return nil unless found
      value = Cookies.deserialize(found[0], serializer)
      rotate_on_read(name, value) if found[1] && value
      value
    end

    def []=(name : String | Symbol, value : String) : Nil
      @jar.write(name.to_s, Cookies.encrypt(Cookies.serialize(value, serializer), @purpose))
    end

    def delete(name : String | Symbol) : Nil
      @jar.delete(name)
    end

    private def serializer : Symbol
      Cookies.normalize_serializer(@serializer || Cookies.serializer)
    end

    private def rotate_on_read(name : String | Symbol, value : String) : Nil
      self[name] = value
    end
  end
end
