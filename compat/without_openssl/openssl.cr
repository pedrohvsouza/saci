# Stands in for the stdlib's `openssl` in `-Dwithout_openssl` builds of apps
# whose PostgreSQL shard requires it, so `libssl` and `libcrypto` are not linked:
#
#     CRYSTAL_PATH=lib/saci/compat/without_openssl:$(crystal env CRYSTAL_PATH) \
#       crystal build src/app.cr -Dwithout_openssl
#
# It covers what the shard uses to authenticate (SCRAM-SHA-256). A connection
# that needs TLS raises instead of going on without it.
require "saci/crypto_primitives"

{% unless flag?(:without_openssl) %}
  {% raise "lib/saci/compat/without_openssl is only for -Dwithout_openssl builds" %}
{% end %}

module OpenSSL
  class Error < Exception
  end

  enum Algorithm
    SHA256
  end

  class Digest
    @data = IO::Memory.new

    def initialize(name : String)
      raise Error.new("Digest #{name} needs OpenSSL (built with -Dwithout_openssl)") unless name == "SHA256"
    end

    def update(data : Bytes | String) : self
      @data.write(data.to_slice)
      self
    end

    def final : Bytes
      Saci::CryptoPrimitives::SHA256.digest(@data.to_slice)
    end
  end

  class HMAC
    def self.digest(algorithm : Algorithm, key : Bytes | String, data : Bytes | String) : Bytes
      Saci::CryptoPrimitives::HMAC.sha256(key, data)
    end
  end

  module PKCS5
    def self.pbkdf2_hmac(secret : String, salt : Bytes | String, iterations : Int32, *, algorithm : Algorithm, key_size : Int32) : Bytes
      raise ArgumentError.new("iterations must be positive") unless iterations > 0
      key = Bytes.new(key_size)
      block = Bytes.new(salt.bytesize + 4)
      salt.to_slice.copy_to(block)
      digest = Bytes.new(32)
      sum = Bytes.new(32)
      offset = 0
      index = 1_u32
      while offset < key_size
        IO::ByteFormat::BigEndian.encode(index, block[salt.bytesize, 4])
        Saci::CryptoPrimitives::HMAC.sha256_into(secret.to_slice, block, digest)
        digest.copy_to(sum)
        (iterations - 1).times do
          Saci::CryptoPrimitives::HMAC.sha256_into(secret.to_slice, digest, digest)
          32.times { |i| sum[i] ^= digest[i] }
        end
        size = Math.min(32, key_size - offset)
        sum[0, size].copy_to(key + offset)
        offset += size
        index += 1
      end
      key
    end
  end

  module SSL
    NO_TLS = "The database asked for TLS and this program was built with -Dwithout_openssl. Connect with sslmode=disable or build it with OpenSSL"

    enum VerifyMode
      NONE
      PEER
    end

    # Compilers look for `OpenSSL::SSL::Context::Client` to give their HTTP client
    # OpenSSL support. Reached through an included module, the shard finds it and
    # they do not.
    module Contexts
      class Client
        property verify_mode : VerifyMode = VerifyMode::PEER

        def initialize
          raise Error.new(NO_TLS)
        end

        def certificate_chain=(path : String)
        end

        def private_key=(path : String)
        end

        def ca_certificates=(path : String)
        end
      end
    end

    module Context
      include Contexts
    end

    abstract class Socket < IO
      class Client < Socket
        property? closed = true
        property? sync = false

        def initialize(io : IO, context : Context::Client, sync_close : Bool = false, hostname : String? = nil)
          raise Error.new(NO_TLS)
        end

        def read(slice : Bytes) : Int32
          raise Error.new(NO_TLS)
        end

        def write(slice : Bytes) : Nil
          raise Error.new(NO_TLS)
        end

        def peer_certificate : X509::Certificate
          raise Error.new(NO_TLS)
        end
      end
    end
  end

  module X509
    class Certificate
      def signature_algorithm : String
        raise Error.new(SSL::NO_TLS)
      end

      def digest(algorithm_name : String) : Bytes
        raise Error.new(SSL::NO_TLS)
      end
    end
  end
end
