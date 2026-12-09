require "openssl"
require "openssl/hmac"
require "crypto/subtle"
require "yaml"

module Saci
  # Minimal AES-256-GCM binding. The stdlib `OpenSSL::Cipher` binds accessor
  # symbols (`EVP_CIPHER_key_length`, …) that OpenSSL ≥ 3.2 removed, so it
  # cannot link on modern systems; this declares only the long-stable
  # Init/Update/Final + cipher symbols (present from 1.1 through 3.x) and
  # reuses stdlib `LibCrypto` for the rest. Revisit if stdlib fixes its own.
  lib LibSaciGcm
    fun aes_256_gcm = EVP_aes_256_gcm : LibCrypto::EVP_CIPHER
    fun encrypt_init = EVP_EncryptInit_ex(ctx : LibCrypto::EVP_CIPHER_CTX, cipher : LibCrypto::EVP_CIPHER, engine : Void*, key : UInt8*, iv : UInt8*) : Int32
    fun decrypt_init = EVP_DecryptInit_ex(ctx : LibCrypto::EVP_CIPHER_CTX, cipher : LibCrypto::EVP_CIPHER, engine : Void*, key : UInt8*, iv : UInt8*) : Int32
    fun encrypt_update = EVP_EncryptUpdate(ctx : LibCrypto::EVP_CIPHER_CTX, ciphertext : UInt8*, ciphertext_len : Int32*, plaintext : UInt8*, len : Int32) : Int32
    fun decrypt_update = EVP_DecryptUpdate(ctx : LibCrypto::EVP_CIPHER_CTX, plaintext : UInt8*, plaintext_len : Int32*, ciphertext : UInt8*, len : Int32) : Int32
    fun encrypt_final = EVP_EncryptFinal_ex(ctx : LibCrypto::EVP_CIPHER_CTX, ciphertext : UInt8*, ciphertext_len : Int32*) : Int32
    fun decrypt_final = EVP_DecryptFinal_ex(ctx : LibCrypto::EVP_CIPHER_CTX, plaintext : UInt8*, plaintext_len : Int32*) : Int32
  end

  # Authenticated encryption for credentials (random 96-bit IV per message,
  # 128-bit tag; envelope is `base64(iv) + base64(ciphertext) + base64(tag)`).
  module MessageEncryptor
    class Error < Exception
    end

    IV_LEN  = 12
    TAG_LEN = 16

    # *iv* defaults to 12 random bytes. Pass one only for deterministic
    # encryption (the same plaintext must map to the same envelope), and
    # derive it from the plaintext so distinct messages never share an IV.
    def self.encrypt_and_sign(key : Bytes, plaintext : Bytes, iv : Bytes? = nil) : String
      raise Error.new("AES-256-GCM needs a 32-byte key") unless key.size == 32
      if given = iv
        raise Error.new("AES-256-GCM needs a 12-byte iv") unless given.size == IV_LEN
      else
        given = Bytes.new(IV_LEN)
        Random::Secure.random_bytes(given)
      end
      iv = given
      ctx = LibCrypto.evp_cipher_ctx_new
      begin
        raise Error.new("encrypt init failed") unless LibSaciGcm.encrypt_init(ctx, LibSaciGcm.aes_256_gcm, nil, key.to_unsafe, iv.to_unsafe) == 1
        buf = Bytes.new(plaintext.size + 16)
        buf_len = 0
        raise Error.new("encrypt update failed") unless LibSaciGcm.encrypt_update(ctx, buf.to_unsafe, pointerof(buf_len), plaintext.to_unsafe, plaintext.size) == 1
        fin = Bytes.new(16)
        fin_len = 0
        raise Error.new("encrypt final failed") unless LibSaciGcm.encrypt_final(ctx, fin.to_unsafe, pointerof(fin_len)) == 1
        tag = Bytes.new(TAG_LEN)
        raise Error.new("tag read failed") unless LibCrypto.evp_cipher_ctx_ctrl(ctx, 0x10, TAG_LEN, tag.to_unsafe.as(Void*)) == 1
        [iv, buf[0, buf_len] + fin[0, fin_len], tag].map { |part| Base64.strict_encode(part) }.join("--")
      ensure
        LibCrypto.evp_cipher_ctx_free(ctx)
      end
    end

    def self.decrypt_and_verify(key : Bytes, envelope : String) : Bytes
      raise Error.new("AES-256-GCM needs a 32-byte key") unless key.size == 32
      parts = envelope.split("--")
      raise Error.new("malformed envelope") unless parts.size == 3
      iv, ciphertext, tag = parts.map { |part| Base64.decode(part) }
      raise Error.new("bad iv length") unless iv.size == IV_LEN
      raise Error.new("bad tag length") unless tag.size == TAG_LEN
      ctx = LibCrypto.evp_cipher_ctx_new
      begin
        raise Error.new("decrypt init failed") unless LibSaciGcm.decrypt_init(ctx, LibSaciGcm.aes_256_gcm, nil, key.to_unsafe, iv.to_unsafe) == 1
        raise Error.new("tag rejected") unless LibCrypto.evp_cipher_ctx_ctrl(ctx, 0x11, tag.size, tag.to_unsafe.as(Void*)) == 1
        buf = Bytes.new(ciphertext.size + 16)
        buf_len = 0
        raise Error.new("decrypt update failed") unless LibSaciGcm.decrypt_update(ctx, buf.to_unsafe, pointerof(buf_len), ciphertext.to_unsafe, ciphertext.size) == 1
        fin = Bytes.new(16)
        fin_len = 0
        raise Error.new("authentication failed") unless LibSaciGcm.decrypt_final(ctx, fin.to_unsafe, pointerof(fin_len)) == 1
        buf[0, buf_len] + fin[0, fin_len]
      ensure
        LibCrypto.evp_cipher_ctx_free(ctx)
      end
    rescue ex : Error
      raise ex
    rescue
      raise Error.new("decryption failed")
    end
  end
end

module Saci
  # Keyed hashing for values that must be matched but never stored or
  # recovered, such as blind indexes on national identifiers.
  #
  # ```
  # Saci::Crypto.hmac_hex(:national_id_index, "12345678909")    # => "9f2c…" (64 hex chars)
  # Saci::Crypto.blind_index(:national_id_index, "12345678909") # => "v1:9f2c…"
  # ```
  #
  # Keys come from the encrypted credentials under `hmac_keys`, either a
  # single secret (version 1) or one secret per version. The highest
  # version is the current one; older versions stay readable so lookups
  # keep matching rows written before a rotation:
  #
  # ```yaml
  # hmac_keys:
  #   national_id_index: "<saci secret>"
  #   phone_index:
  #     v1: "<old secret>"
  #     v2: "<new secret>"
  # ```
  #
  # `register_hmac_key` sets keys from code (tests, keys from the
  # environment) and wins over credentials. A missing key raises
  # `MissingKey`: there is no fallback to `secret_key_base`, because
  # rotating that secret would silently break every stored index.
  module Crypto
    class MissingKey < Exception
    end

    @@registered = {} of String => Hash(Int32, String)
    @@loaded = {} of String => Hash(Int32, String)
    @@mutex = Mutex.new

    def self.register_hmac_key(name : String | Symbol, material : String, version : Int32 = 1) : Nil
      raise ArgumentError.new("hmac key #{name} is empty") if material.empty?
      raise ArgumentError.new("hmac key version must be positive") if version < 1
      @@mutex.synchronize do
        (@@registered[name.to_s] ||= {} of Int32 => String)[version] = material
        @@loaded.delete(name.to_s)
      end
    end

    # Forgets registered keys and the keys read from credentials.
    def self.reset_hmac_keys! : Nil
      @@mutex.synchronize do
        @@registered.clear
        @@loaded.clear
      end
    end

    # Known versions of a key, current (highest) first.
    def self.hmac_key_versions(name : String | Symbol) : Array(Int32)
      keys_for(name.to_s).keys.sort.reverse!
    end

    def self.current_hmac_key_version(name : String | Symbol) : Int32
      hmac_key_versions(name).first
    end

    # HMAC-SHA256 of `data` with the key `name`, as lowercase hex.
    # `version:` picks an older key (default: the current one).
    def self.hmac_hex(key_name : String | Symbol, data : String, version : Int32? = nil) : String
      keys = keys_for(key_name.to_s)
      version ||= keys.keys.max
      material = keys[version]? || raise MissingKey.new("hmac key #{key_name} has no version #{version}")
      OpenSSL::HMAC.hexdigest(:sha256, material, data)
    end

    # `hmac_hex` prefixed with its key version (`"v2:…"`), so stored values
    # say which key produced them and rotation can keep matching old rows.
    def self.blind_index(key_name : String | Symbol, data : String, version : Int32? = nil) : String
      version ||= current_hmac_key_version(key_name)
      "v#{version}:#{hmac_hex(key_name, data, version)}"
    end

    # `blind_index` under every known version, current first: the values
    # a lookup must match while old rows are still being rewritten.
    def self.blind_index_candidates(key_name : String | Symbol, data : String) : Array(String)
      hmac_key_versions(key_name).map { |version| blind_index(key_name, data, version) }
    end

    def self.secure_compare(a : String, b : String) : Bool
      ::Crypto::Subtle.constant_time_compare(a, b)
    end

    private def self.keys_for(name : String) : Hash(Int32, String)
      found = @@mutex.synchronize { @@registered[name]?.try(&.dup) || @@loaded[name]? }
      return found if found && !found.empty?
      loaded = credential_keys(name)
      if loaded.empty?
        raise MissingKey.new("hmac key #{name.inspect} is not configured: add hmac_keys.#{name} to the credentials or call Saci::Crypto.register_hmac_key")
      end
      @@mutex.synchronize { @@loaded[name] = loaded }
      loaded
    end

    private def self.credential_keys(name : String) : Hash(Int32, String)
      result = {} of Int32 => String
      node = begin
        Credentials.read["hmac_keys"]?.try(&.as_h?).try(&.[YAML::Any.new(name)]?)
      rescue
        nil
      end
      return result unless node
      if single = node.as_s?
        result[1] = single unless single.empty?
      elsif versions = node.as_h?
        versions.each do |version, material|
          number = version.to_s.lchop('v').to_i?
          value = material.as_s? || material.raw.to_s
          result[number] = value if number && number > 0 && !value.empty?
        end
      end
      result
    end
  end
end
