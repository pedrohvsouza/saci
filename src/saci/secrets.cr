require "base64"
require "openssl/hmac"

require "openssl/hmac"
require "crypto/subtle"

module Saci
  class CookieOverflow < Exception
  end

  # Application secret + signed values. The secret comes from
  # `SECRET_KEY_BASE`; without it, a random dev secret is generated once and
  # persisted to `tmp/.dev_secret` (never commit it — add `tmp/` to
  # `.gitignore`). In production there is no fallback: booting without a
  # secret raises instead of silently running with an insecure default.
  module Secrets
    class MissingSecretInProduction < Exception
    end

    @@secret : String? = nil
    @@mutex = Mutex.new
    @@env_secret : String? = nil
    @@env_secret_mutex = Mutex.new

    def self.secret_key_base : String
      if env = environment_secret
        return env
      end
      if from_creds = credentials_secret
        return from_creds
      end
      if Saci.env == "production" || Saci.env == "staging"
        raise MissingSecretInProduction.new(
          "SECRET_KEY_BASE is not set (and no secret_key_base in credentials). " \
          "Refusing to boot in #{Saci.env} with a generated dev secret. " \
          "Set SECRET_KEY_BASE (e.g. from `saci secret`) and restart.")
      end
      @@mutex.synchronize do
        @@secret ||= begin
          path = "tmp/.dev_secret"
          if File.exists?(path)
            File.read(path).strip
          else
            STDERR.puts "[saci] WARNING: SECRET_KEY_BASE is not set — using a generated dev secret at #{path}. Set SECRET_KEY_BASE in production."
            Dir.mkdir_p("tmp")
            token = generate_secret
            File.write(path, token)
            token
          end
        end
      end
    end

    # `ENV["SECRET_KEY_BASE"]` without copying the environment value on every
    # lookup: the cached String is reused while the process environment still
    # holds the same bytes.
    private def self.environment_secret : String?
      ptr = LibC.getenv("SECRET_KEY_BASE")
      return nil if ptr.null?
      len = LibC.strlen(ptr)
      return nil if len == 0
      cached = @@env_secret_mutex.synchronize { @@env_secret }
      if cached && cached.bytesize == len.to_i64
        bytes = cached.to_unsafe
        i = 0
        while i < len
          break if bytes[i] != ptr[i]
          i += 1
        end
        return cached if i == len
      end
      value = String.new(ptr, len.to_i32)
      @@env_secret_mutex.synchronize { @@env_secret = value }
      value
    end

    # Reads `secret_key_base` from the encrypted credentials file, if the
    # file and master key are present. Never raises (returns nil).
    private def self.credentials_secret : String?
      value = Credentials.dig("secret_key_base")
      value.nil? || value.empty? ? nil : value
    rescue
      nil
    end

    # 128 hex chars of secure randomness (also backing `saci secret`).
    def self.generate_secret : String
      bytes = Bytes.new(64)
      Random::Secure.random_bytes(bytes)
      bytes.hexstring
    end

    # Clears the memoized secret (spec isolation).
    def self.reset_secret_key_base! : Nil
      @@mutex.synchronize { @@secret = nil }
    end

    # Derives a 32-byte AES key for `purpose` (e.g. `"cookie"`,
    # `"session"`) from the app secret via HMAC-SHA256. Purpose separation
    # means a value encrypted for one use never decrypts for another.
    # (HMAC, not `Digest`, because stdlib digests can't link on OpenSSL ≥ 3.2.)
    #
    # Memoized per (secret, purpose): the derivation costs an HMAC, and
    # every encrypted cookie read and write needs the key. Callers must not
    # mutate the returned bytes.
    def self.encrypted_key(purpose : String) : Bytes
      secret = secret_key_base
      cache_key = {secret, purpose}
      if key = @@key_mutex.synchronize { @@derived_keys[cache_key]? }
        return key
      end
      key = OpenSSL::HMAC.digest(:sha256, secret, "saci-encrypted-v1/#{purpose}")
      @@key_mutex.synchronize do
        @@derived_keys.clear if @@derived_keys.size >= 64
        @@derived_keys[cache_key] = key
      end
      key
    end

    @@key_mutex = Mutex.new
    @@derived_keys = {} of {String, String} => Bytes

    # `payload--hmac(payload)` with a URL-safe payload encoding.
    def self.sign(payload : String) : String
      encoded_size = (payload.bytesize * 4 + 2) // 3
      String.build(encoded_size + 66) do |io|
        append_base64url(io, payload.to_slice)
        encoded = Slice.new(io.buffer, io.bytesize)
        hmac_sha256(secret_key_base, encoded) do |digest|
          io << "--"
          append_hex(io, digest)
        end
      end
    end

    # :nodoc:
    def self.append_hex(io : IO, digest : Bytes) : Nil
      hex = "0123456789abcdef"
      digest.each do |byte|
        io.write_byte(hex.to_unsafe[byte >> 4])
        io.write_byte(hex.to_unsafe[byte & 0x0f])
      end
    end

    # :nodoc:
    def self.append_base64url(io : IO, data : Bytes) : Nil
      alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
      chars = alphabet.to_unsafe
      size = data.size
      i = 0
      while i + 3 <= size
        n = (data[i].to_u32 << 16) | (data[i + 1].to_u32 << 8) | data[i + 2].to_u32
        io.write_byte(chars[(n >> 18) & 63])
        io.write_byte(chars[(n >> 12) & 63])
        io.write_byte(chars[(n >> 6) & 63])
        io.write_byte(chars[n & 63])
        i += 3
      end
      remaining = size - i
      if remaining == 1
        n = data[i].to_u32 << 16
        io.write_byte(chars[(n >> 18) & 63])
        io.write_byte(chars[(n >> 12) & 63])
      elsif remaining == 2
        n = (data[i].to_u32 << 16) | (data[i + 1].to_u32 << 8)
        io.write_byte(chars[(n >> 18) & 63])
        io.write_byte(chars[(n >> 12) & 63])
        io.write_byte(chars[(n >> 6) & 63])
      end
    end

    # Computes HMAC-SHA256 into a stack buffer and yields the digest slice.
    # The slice is only valid for the duration of the block.
    # :nodoc:
    def self.hmac_sha256(key, data, & : Bytes ->) : Nil
      key_slice = key.to_slice
      data_slice = data.to_slice
      digest = uninitialized UInt8[32]
      LibCrypto.hmac(LibCrypto.evp_sha256, key_slice, key_slice.size,
        data_slice, data_slice.size, digest.to_slice, out buffer_len)
      yield digest.to_slice[0, buffer_len.to_i]
    end

    private def self.hex_nibble(value : UInt8) : UInt8
      value < 10 ? (48_u8 + value) : (87_u8 + value)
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

    # Returns the payload, or nil when tampered/malformed.
    def self.verify_signed(signed : String) : String?
      # Signature is fixed-width (SHA256 hex); split from the right so `--`
      # inside the payload encoding can never confuse parsing.
      size = signed.bytesize
      return nil if size < 67
      bytes = signed.to_slice
      return nil unless bytes[size - 66] == '-'.ord.to_u8 && bytes[size - 65] == '-'.ord.to_u8
      encoded = bytes[0, size - 66]
      return nil if encoded.empty?
      valid = false
      hmac_sha256(secret_key_base, encoded) do |digest|
        valid = constant_time_hex_match?(digest, bytes[size - 64, 64])
      end
      return nil unless valid
      Base64.decode_string(encoded)
    rescue
      nil
    end
  end
end
