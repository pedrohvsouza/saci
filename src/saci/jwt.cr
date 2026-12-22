require "base64"
require "json"
require "openssl/hmac"
require "crypto/subtle"

module Saci
  # Minimal, dependency-free JSON Web Token (JWT) support — HS256/HS384/
  # HS512 only (HMAC), matching the `jwt` shard's common surface without
  # pulling a dependency into the framework.
  #
  # ```
  # token = Saci::JWT.encode({"sub" => "42", "iss" => "saci"}, SECRET,
  #   algorithm: :hs256,
  #   headers: {"kid" => "2026-10"})
  #
  # payload = Saci::JWT.decode(token, SECRET)  # nil on any problem
  # payload = Saci::JWT.decode!(token, SECRET) # raises Saci::JWT::Error
  # payload["sub"].as_s                        # => "42"
  # ```
  #
  # Security properties:
  # * The `alg` header never selects the algorithm on its own: the caller
  #   passes an allow-list (`algorithms:`), and the header must name one of
  #   those. `none` is always rejected, even if a caller lists it.
  # * Signatures are compared in constant time (`::Crypto::Subtle`).
  # * Base64url without padding is used on both sides.
  # * `exp`, `nbf`, `iat`, `iss`, `aud` and `sub` are validated when
  #   present (and when their `verify_*` switch is on). A small `leeway:`
  #   absorbs clock skew.
  #
  # `decode` returns the payload hash (or nil); use `decode_with_header`
  # when the header is needed too.
  module JWT
    class Error < Exception
    end

    class MalformedToken < Error
    end

    class InvalidSignature < Error
    end

    class InvalidAlgorithm < Error
    end

    class ExpiredSignature < Error
    end

    class NotYetValid < Error
    end

    class InvalidClaim < Error
    end

    # A verified token: decoded header + payload.
    struct Decoded
      getter header : Hash(String, JSON::Any)
      getter payload : Hash(String, JSON::Any)

      def initialize(@header : Hash(String, JSON::Any), @payload : Hash(String, JSON::Any))
      end

      def [](key : String) : JSON::Any
        payload[key]
      end

      def []?(key : String) : JSON::Any?
        payload[key]?
      end
    end

    ALGORITHMS = {
      hs256: {"HS256", OpenSSL::Algorithm::SHA256},
      hs384: {"HS384", OpenSSL::Algorithm::SHA384},
      hs512: {"HS512", OpenSSL::Algorithm::SHA512},
    }

    EMPTY_HEADERS = {} of String => String

    BASE64URL_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

    # Writes Base64url-encoded bytes into *target* without padding, streaming
    # through a single IO::Buffered-style wrapper so a JSON payload can be
    # encoded directly into the token string.
    private class Base64UrlWriter < IO
      @b0 = 0_u8
      @b1 = 0_u8
      @count = 0

      def initialize(@target : String::Builder)
      end

      def read(slice : Bytes) : Int32
        raise IO::Error.new("response body is write-only")
      end

      def write_byte(byte : UInt8) : Nil
        case @count
        when 0
          @b0 = byte
          @count = 1
        when 1
          @b1 = byte
          @count = 2
        else
          emit(@b0, @b1, byte)
          @count = 0
        end
      end

      def write(slice : Bytes) : Nil
        return if slice.empty?
        i = 0
        size = slice.size
        if @count == 1
          @b1 = slice[0]
          i = 1
          if i >= size
            @count = 2
            return
          end
          emit(@b0, @b1, slice[1])
          i = 2
          @count = 0
        elsif @count == 2
          emit(@b0, @b1, slice[0])
          i = 1
          @count = 0
        end
        while i + 3 <= size
          emit(slice[i], slice[i + 1], slice[i + 2])
          i += 3
        end
        remaining = size - i
        if remaining == 1
          @b0 = slice[i]
          @count = 1
        elsif remaining == 2
          @b0 = slice[i]
          @b1 = slice[i + 1]
          @count = 2
        end
      end

      def flush : Nil
        case @count
        when 1
          n = @b0.to_u32 << 16
          chars = BASE64URL_CHARS.to_unsafe
          @target.write_byte(chars[(n >> 18) & 63])
          @target.write_byte(chars[(n >> 12) & 63])
        when 2
          n = (@b0.to_u32 << 16) | (@b1.to_u32 << 8)
          chars = BASE64URL_CHARS.to_unsafe
          @target.write_byte(chars[(n >> 18) & 63])
          @target.write_byte(chars[(n >> 12) & 63])
          @target.write_byte(chars[(n >> 6) & 63])
        end
        @count = 0
      end

      private def emit(a : UInt8, b : UInt8, c : UInt8) : Nil
        n = (a.to_u32 << 16) | (b.to_u32 << 8) | c.to_u32
        chars = BASE64URL_CHARS.to_unsafe
        @target.write_byte(chars[(n >> 18) & 63])
        @target.write_byte(chars[(n >> 12) & 63])
        @target.write_byte(chars[(n >> 6) & 63])
        @target.write_byte(chars[n & 63])
      end
    end

    # Encodes *payload* as a compact JWS. *payload* may be any `Hash` whose
    # values are JSON-friendly (JSON::Any, strings, numbers, bools, nil or
    # anything with a useful `to_s`). *headers* adds custom JOSE headers
    # (`kid`, `cty`, ...); `alg`/`typ` are reserved.
    #
    # Raises `InvalidAlgorithm` for `none`/unknown algorithms.
    def self.encode(payload : Hash, key : String | Bytes, algorithm : Symbol = :hs256, headers : Hash = EMPTY_HEADERS) : String
      alg_name, digest_alg = algorithm_for(algorithm)

      String.build(256) do |io|
        if headers.empty?
          io << default_encoded_header(alg_name)
        else
          writer = Base64UrlWriter.new(io)
          writer.write_byte('{'.ord.to_u8)
          first = true
          has_typ = false
          headers.each do |name, value|
            key_name = name.to_s
            raise InvalidAlgorithm.new("the 'alg' header is set by the algorithm argument") if equals_ascii_ci?(key_name, "alg")
            has_typ = true if key_name == "typ"
            unless first
              writer.write_byte(','.ord.to_u8)
            end
            first = false
            write_json_string(writer, key_name)
            writer.write_byte(':'.ord.to_u8)
            write_json_value(writer, value)
          end
          unless first
            writer.write_byte(','.ord.to_u8)
          end
          write_json_string(writer, "alg")
          writer.write_byte(':'.ord.to_u8)
          write_json_string(writer, alg_name)
          unless has_typ
            writer.write_byte(','.ord.to_u8)
            write_json_string(writer, "typ")
            writer.write_byte(':'.ord.to_u8)
            write_json_string(writer, "JWT")
          end
          writer.write_byte('}'.ord.to_u8)
          writer.flush
        end

        io << '.'

        payload_writer = Base64UrlWriter.new(io)
        payload_writer.write_byte('{'.ord.to_u8)
        first = true
        payload.each do |name, value|
          unless first
            payload_writer.write_byte(','.ord.to_u8)
          end
          first = false
          write_json_string(payload_writer, name.to_s)
          payload_writer.write_byte(':'.ord.to_u8)
          write_json_value(payload_writer, value)
        end
        payload_writer.write_byte('}'.ord.to_u8)
        payload_writer.flush

        signing_input = Slice.new(io.buffer, io.bytesize)
        digest = uninitialized UInt8[64]
        digest_len = hmac_into(digest_alg, key, signing_input, digest.to_slice)
        io.write_byte('.'.ord.to_u8)
        append_base64url(io, digest.to_slice[0, digest_len])
      end
    end

    # Decodes and verifies *token*, returning the payload hash. Returns nil
    # for any malformed/expired/tampered token (use `decode!` to raise).
    #
    # *algorithms* is the allow-list. It defaults to `[:hs256]`; pass
    # `[:hs256, :hs384, :hs512]` to accept every supported family.
    def self.decode(token : String, key : String | Bytes, algorithms : Array(Symbol) = [:hs256],
                    verify_exp : Bool = true, verify_nbf : Bool = true, verify_iat : Bool = true,
                    issuer : String? = nil, audience : String? = nil, subject : String? = nil,
                    leeway : Time::Span = Time::Span.zero) : Hash(String, JSON::Any)?
      decode!(token, key, algorithms, verify_exp: verify_exp, verify_nbf: verify_nbf,
        verify_iat: verify_iat, issuer: issuer, audience: audience, subject: subject,
        leeway: leeway)
    rescue Error
      nil
    end

    # Single-algorithm convenience overload.
    def self.decode(token : String, key : String | Bytes, algorithms : Symbol,
                    verify_exp : Bool = true, verify_nbf : Bool = true, verify_iat : Bool = true,
                    issuer : String? = nil, audience : String? = nil, subject : String? = nil,
                    leeway : Time::Span = Time::Span.zero) : Hash(String, JSON::Any)?
      decode(token, key, [algorithms], verify_exp: verify_exp, verify_nbf: verify_nbf,
        verify_iat: verify_iat, issuer: issuer, audience: audience, subject: subject,
        leeway: leeway)
    end

    # Decodes and verifies *token*, raising a `Saci::JWT::Error` subclass on
    # failure. Never returns nil.
    def self.decode!(token : String, key : String | Bytes, algorithms : Array(Symbol) = [:hs256],
                     verify_exp : Bool = true, verify_nbf : Bool = true, verify_iat : Bool = true,
                     issuer : String? = nil, audience : String? = nil, subject : String? = nil,
                     leeway : Time::Span = Time::Span.zero) : Hash(String, JSON::Any)
      verify_token(token, key, algorithms, verify_exp, verify_nbf, verify_iat,
        issuer, audience, subject, leeway, Time.utc).payload
    end

    # Single-algorithm convenience overload.
    def self.decode!(token : String, key : String | Bytes, algorithms : Symbol,
                     verify_exp : Bool = true, verify_nbf : Bool = true, verify_iat : Bool = true,
                     issuer : String? = nil, audience : String? = nil, subject : String? = nil,
                     leeway : Time::Span = Time::Span.zero) : Hash(String, JSON::Any)
      decode!(token, key, [algorithms], verify_exp: verify_exp, verify_nbf: verify_nbf,
        verify_iat: verify_iat, issuer: issuer, audience: audience, subject: subject,
        leeway: leeway)
    end

    # Like `decode!`, but returns header + payload.
    def self.decode_with_header(token : String, key : String | Bytes, algorithms : Array(Symbol) = [:hs256],
                                verify_exp : Bool = true, verify_nbf : Bool = true, verify_iat : Bool = true,
                                issuer : String? = nil, audience : String? = nil, subject : String? = nil,
                                leeway : Time::Span = Time::Span.zero) : Decoded
      verify_token(token, key, algorithms, verify_exp, verify_nbf, verify_iat,
        issuer, audience, subject, leeway, Time.utc)
    end

    private def self.verify_token(token : String, key : String | Bytes, algorithms : Array(Symbol),
                                  verify_exp : Bool, verify_nbf : Bool, verify_iat : Bool,
                                  issuer : String?, audience : String?, subject : String?,
                                  leeway : Time::Span, now : Time) : Decoded
      algorithms.each do |algorithm|
        if algorithm == :none
          raise InvalidAlgorithm.new("the 'none' algorithm is not allowed")
        end
        algorithm_for(algorithm)
      end
      raise InvalidAlgorithm.new("no algorithms allowed") if algorithms.empty?

      bytes = token.to_slice
      size = bytes.size
      dot1 = -1
      dot2 = -1
      i = 0
      while i < size
        if bytes[i] == 46_u8
          if dot1 < 0
            dot1 = i
          elsif dot2 < 0
            dot2 = i
          else
            raise MalformedToken.new("a JWT must have three dot-separated segments")
          end
        end
        i += 1
      end
      if dot1 < 0 || dot2 < 0
        raise MalformedToken.new("a JWT must have three dot-separated segments")
      end
      header_slice = bytes[0, dot1]
      payload_slice = bytes[dot1 + 1, dot2 - dot1 - 1]
      signature_slice = bytes[dot2 + 1, size - dot2 - 1]
      if header_slice.empty? || payload_slice.empty? || signature_slice.empty?
        raise MalformedToken.new("JWT segments must not be empty")
      end

      header = parse_object(base64url_decode_string(header_slice), "header")
      payload = parse_object(base64url_decode_string(payload_slice), "payload")

      alg = header["alg"]?.try(&.as_s?)
      raise MalformedToken.new("missing 'alg' header") if alg.nil?
      raise InvalidAlgorithm.new("the 'none' algorithm is not allowed") if equals_ascii_ci?(alg, "none")

      selected : OpenSSL::Algorithm? = nil
      algorithms.each do |algorithm|
        name, digest = algorithm_for(algorithm)
        if equals_ascii_ci?(alg, name)
          selected = digest
          break
        end
      end
      digest_alg = selected || raise InvalidAlgorithm.new("algorithm '#{alg}' is not allowed")

      signing_input = bytes[0, dot2]
      expected = uninitialized UInt8[64]
      expected_len = hmac_into(digest_alg, key, signing_input, expected.to_slice)
      if signature_slice.size % 4 == 1
        raise MalformedToken.new("invalid base64url encoding")
      end
      if (signature_slice.size * 3) // 4 > expected.size
        signature_slice.each do |byte|
          raise MalformedToken.new("invalid base64url character") if base64url_value(byte) == 255_u8
        end
        raise InvalidSignature.new("signature verification failed")
      end
      actual_signature = uninitialized UInt8[64]
      actual_len = decode_base64url_into(signature_slice, actual_signature.to_slice)
      unless expected_len == actual_len &&
             ::Crypto::Subtle.constant_time_compare(expected.to_slice[0, expected_len], actual_signature.to_slice[0, actual_len])
        raise InvalidSignature.new("signature verification failed")
      end

      leeway_seconds = leeway.total_seconds
      now_seconds = now.to_unix.to_f64

      if value = numeric_claim(payload, "exp")
        if verify_exp && now_seconds > value + leeway_seconds
          raise ExpiredSignature.new("token has expired")
        end
      end

      if value = numeric_claim(payload, "nbf")
        if verify_nbf && now_seconds + leeway_seconds < value
          raise NotYetValid.new("token is not valid yet")
        end
      end

      if value = numeric_claim(payload, "iat")
        if verify_iat && now_seconds + leeway_seconds < value
          raise InvalidClaim.new("'iat' is in the future")
        end
      end

      if wanted = issuer
        actual_issuer = payload["iss"]?.try(&.as_s?)
        unless actual_issuer && ::Crypto::Subtle.constant_time_compare(wanted, actual_issuer)
          raise InvalidClaim.new("'iss' does not match")
        end
      end

      if wanted = audience
        actual = payload["aud"]?
        matched = case raw = actual.try(&.raw)
                  when String
                    ::Crypto::Subtle.constant_time_compare(wanted, raw)
                  when Array
                    raw.any? do |entry|
                      candidate = entry.as_s?
                      candidate && ::Crypto::Subtle.constant_time_compare(wanted, candidate)
                    end
                  else
                    false
                  end
        raise InvalidClaim.new("'aud' does not match") unless matched
      end

      if wanted = subject
        actual_subject = payload["sub"]?.try(&.as_s?)
        unless actual_subject && ::Crypto::Subtle.constant_time_compare(wanted, actual_subject)
          raise InvalidClaim.new("'sub' does not match")
        end
      end

      Decoded.new(header, payload)
    end

    # Parses a numeric claim, rejecting non-numeric values outright.
    private def self.numeric_claim(payload : Hash(String, JSON::Any), name : String) : Float64?
      claim = payload[name]?
      return nil if claim.nil?
      raw = claim.raw
      case raw
      when Int
        raw.to_f64
      when Float
        raw
      else
        raise InvalidClaim.new("'#{name}' must be numeric")
      end
    end

    private def self.parse_object(json : String, which : String) : Hash(String, JSON::Any)
      value = JSON.parse(json)
      hash = value.as_h?
      raise MalformedToken.new("JWT #{which} must be a JSON object") if hash.nil?
      hash
    rescue JSON::ParseException
      raise MalformedToken.new("JWT #{which} is not valid JSON")
    end

    private def self.algorithm_for(algorithm : Symbol) : Tuple(String, OpenSSL::Algorithm)
      case algorithm
      when :hs256 then {"HS256", OpenSSL::Algorithm::SHA256}
      when :hs384 then {"HS384", OpenSSL::Algorithm::SHA384}
      when :hs512 then {"HS512", OpenSSL::Algorithm::SHA512}
      when :none
        raise InvalidAlgorithm.new("the 'none' algorithm is not allowed")
      else
        raise InvalidAlgorithm.new("unsupported JWT algorithm: #{algorithm}")
      end
    end

    private def self.default_encoded_header(alg_name : String) : String
      case alg_name
      when "HS256" then "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"
      when "HS384" then "eyJhbGciOiJIUzM4NCIsInR5cCI6IkpXVCJ9"
      when "HS512" then "eyJhbGciOiJIUzUxMiIsInR5cCI6IkpXVCJ9"
      else              raise InvalidAlgorithm.new("unsupported JWT algorithm: #{alg_name}")
      end
    end

    private def self.hmac_into(digest : OpenSSL::Algorithm, key : String | Bytes, data : Bytes, output : Bytes) : Int32
      key_slice = key.to_slice
      raise Error.new("JWT key must not be empty") if key_slice.empty?
      LibCrypto.hmac(digest.to_evp, key_slice, key_slice.size, data, data.size, output, out buffer_len)
      buffer_len.to_i
    end

    private def self.write_json_float(io : IO, value : Float) : Nil
      if value.nan?
        raise JSON::Error.new("NaN not allowed in JSON")
      elsif value.infinite?
        raise JSON::Error.new("Infinity not allowed in JSON")
      end
      value.to_s(io)
    end

    private def self.write_json_value(io : IO, value) : Nil
      case v = value
      when JSON::Any
        write_json_raw(io, v.raw)
      when String
        write_json_string(io, v)
      when Bool
        io << (v ? "true" : "false")
      when Nil
        io << "null"
      when Int
        v.to_i64.to_s(io)
      when Float
        write_json_float(io, v.to_f64)
      when Time
        io << '"'
        v.to_rfc3339(io)
        io << '"'
      when Array
        io << '['
        v.each_with_index do |item, index|
          io << ',' if index > 0
          write_json_value(io, item)
        end
        io << ']'
      when Hash
        io << '{'
        first = true
        v.each do |name, item|
          unless first
            io << ','
          end
          first = false
          write_json_string(io, name.to_s)
          io << ':'
          write_json_value(io, item)
        end
        io << '}'
      else
        write_json_string(io, v.to_s)
      end
    end

    private def self.write_json_raw(io : IO, value) : Nil
      case v = value
      when Nil
        io << "null"
      when Bool
        io << (v ? "true" : "false")
      when Int64
        v.to_s(io)
      when Float64
        write_json_float(io, v)
      when String
        write_json_string(io, v)
      when Array(JSON::Any)
        io << '['
        v.each_with_index do |item, index|
          io << ',' if index > 0
          write_json_raw(io, item.raw)
        end
        io << ']'
      when Hash(String, JSON::Any)
        io << '{'
        first = true
        v.each do |name, item|
          unless first
            io << ','
          end
          first = false
          write_json_string(io, name)
          io << ':'
          write_json_raw(io, item.raw)
        end
        io << '}'
      else
        write_json_value(io, v)
      end
    end

    private def self.write_json_string(io : IO, value : String) : Nil
      io << '"'
      bytes = value.to_slice
      start = 0
      i = 0
      while i < bytes.size
        byte = bytes[i]
        escape = case byte
                 when 92_u8 then "\\\\"
                 when 34_u8 then "\\\""
                 when  8_u8 then "\\b"
                 when 12_u8 then "\\f"
                 when 10_u8 then "\\n"
                 when 13_u8 then "\\r"
                 when  9_u8 then "\\t"
                 else            nil
                 end
        if escape
          io.write(bytes[start, i - start]) if i > start
          io << escape
          i += 1
          start = i
        elsif byte < 0x20_u8 || byte == 0x7f_u8
          io.write(bytes[start, i - start]) if i > start
          io << "\\u00"
          io << '0' if byte < 0x10_u8
          byte.to_s(io, 16)
          i += 1
          start = i
        else
          i += 1
        end
      end
      io.write(bytes[start, bytes.size - start]) if bytes.size > start
      io << '"'
    end

    private def self.equals_ascii_ci?(value : String, expected : String) : Bool
      return false unless value.bytesize == expected.bytesize
      a = value.to_unsafe
      b = expected.to_unsafe
      i = 0
      while i < expected.bytesize
        x = a[i]
        y = b[i]
        x = x + 32_u8 if x >= 65_u8 && x <= 90_u8
        y = y + 32_u8 if y >= 65_u8 && y <= 90_u8
        return false unless x == y
        i += 1
      end
      true
    end

    # Base64url without padding (RFC 7515 §2).
    def self.base64url_encode(data : Bytes) : String
      Base64.urlsafe_encode(data, false)
    end

    private def self.append_base64url(io : IO, data : Bytes) : Nil
      chars = BASE64URL_CHARS.to_unsafe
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

    private def self.base64url_value(byte : UInt8) : UInt8
      if byte >= 65_u8 && byte <= 90_u8
        byte - 65_u8
      elsif byte >= 97_u8 && byte <= 122_u8
        byte - 97_u8 + 26_u8
      elsif byte >= 48_u8 && byte <= 57_u8
        byte - 48_u8 + 52_u8
      elsif byte == 45_u8
        62_u8
      elsif byte == 95_u8
        63_u8
      else
        255_u8
      end
    end

    private def self.decode_base64url_into(source : Bytes, destination : Bytes) : Int32
      size = source.size
      i = 0
      written = 0
      while i + 4 <= size
        a = base64url_value(source[i])
        b = base64url_value(source[i + 1])
        c = base64url_value(source[i + 2])
        d = base64url_value(source[i + 3])
        if a == 255_u8 || b == 255_u8 || c == 255_u8 || d == 255_u8
          raise MalformedToken.new("invalid base64url character")
        end
        destination[written] = (((a.to_u32 << 2) | (b.to_u32 >> 4)) & 0xff).to_u8
        destination[written + 1] = (((b.to_u32 << 4) | (c.to_u32 >> 2)) & 0xff).to_u8
        destination[written + 2] = (((c.to_u32 << 6) | d.to_u32) & 0xff).to_u8
        written += 3
        i += 4
      end
      remaining = size - i
      if remaining == 1
        raise MalformedToken.new("invalid base64url encoding")
      elsif remaining == 2
        a = base64url_value(source[i])
        b = base64url_value(source[i + 1])
        if a == 255_u8 || b == 255_u8
          raise MalformedToken.new("invalid base64url character")
        end
        destination[written] = (((a.to_u32 << 2) | (b.to_u32 >> 4)) & 0xff).to_u8
        written += 1
      elsif remaining == 3
        a = base64url_value(source[i])
        b = base64url_value(source[i + 1])
        c = base64url_value(source[i + 2])
        if a == 255_u8 || b == 255_u8 || c == 255_u8
          raise MalformedToken.new("invalid base64url character")
        end
        destination[written] = (((a.to_u32 << 2) | (b.to_u32 >> 4)) & 0xff).to_u8
        destination[written + 1] = (((b.to_u32 << 4) | (c.to_u32 >> 2)) & 0xff).to_u8
        written += 2
      end
      written
    end

    private def self.base64url_decode_string(source : Bytes) : String
      raise MalformedToken.new("empty base64url segment") if source.empty?
      if source.size % 4 == 1
        raise MalformedToken.new("invalid base64url encoding")
      end
      decoded_size = (source.size * 3) // 4
      String.new(decoded_size) do |buffer|
        count = decode_base64url_into(source, Slice.new(buffer, decoded_size))
        {count, 0}
      end
    end

    def self.base64url_decode(value : String) : Bytes
      source = value.to_slice
      raise MalformedToken.new("empty base64url segment") if source.empty?
      if source.size % 4 == 1
        raise MalformedToken.new("invalid base64url encoding")
      end
      decoded_size = (source.size * 3) // 4
      destination = Bytes.new(decoded_size)
      decode_base64url_into(source, destination)
      destination
    end
  end
end
