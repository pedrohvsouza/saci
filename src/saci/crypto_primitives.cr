require "crypto/subtle"

module Saci
  # Pure-Crystal cryptographic primitives (SHA-256, HMAC-SHA256, AES-256-GCM).
  #
  # Keeping core hashing, cookie/session signing, CSRF/token MACs, and
  # authenticated encryption in pure Crystal avoids linking `libcrypto` and
  # `libssl` into apps that do not open TLS sockets (saving ~4.4 MB of RSS
  # and avoiding OpenSSL 3.2+ ABI removals) while staying allocation-free on
  # the SHA-256 / HMAC-SHA256 hot paths.
  # :nodoc:
  module CryptoPrimitives
    # FIPS 180-4 SHA-256 using stack-allocated state (zero heap allocations
    # when writing into a caller-supplied 32-byte buffer).
    module SHA256
      K = StaticArray[
        0x428a2f98_u32, 0x71374491_u32, 0xb5c0fbcf_u32, 0xe9b5dba5_u32,
        0x3956c25b_u32, 0x59f111f1_u32, 0x923f82a4_u32, 0xab1c5ed5_u32,
        0xd807aa98_u32, 0x12835b01_u32, 0x243185be_u32, 0x550c7dc3_u32,
        0x72be5d74_u32, 0x80deb1fe_u32, 0x9bdc06a7_u32, 0xc19bf174_u32,
        0xe49b69c1_u32, 0xefbe4786_u32, 0x0fc19dc6_u32, 0x240ca1cc_u32,
        0x2de92c6f_u32, 0x4a7484aa_u32, 0x5cb0a9dc_u32, 0x76f988da_u32,
        0x983e5152_u32, 0xa831c66d_u32, 0xb00327c8_u32, 0xbf597fc7_u32,
        0xc6e00bf3_u32, 0xd5a79147_u32, 0x06ca6351_u32, 0x14292967_u32,
        0x27b70a85_u32, 0x2e1b2138_u32, 0x4d2c6dfc_u32, 0x53380d13_u32,
        0x650a7354_u32, 0x766a0abb_u32, 0x81c2c92e_u32, 0x92722c85_u32,
        0xa2bfe8a1_u32, 0xa81a664b_u32, 0xc24b8b70_u32, 0xc76c51a3_u32,
        0xd192e819_u32, 0xd6990624_u32, 0xf40e3585_u32, 0x106aa070_u32,
        0x19a4c116_u32, 0x1e376c08_u32, 0x2748774c_u32, 0x34b0bcb5_u32,
        0x391c0cb3_u32, 0x4ed8aa4a_u32, 0x5b9cca4f_u32, 0x682e6ff3_u32,
        0x748f82ee_u32, 0x78a5636f_u32, 0x84c87814_u32, 0x8cc70208_u32,
        0x90befffa_u32, 0xa4506ceb_u32, 0xbef9a3f7_u32, 0xc67178f2_u32,
      ]

      struct Context
        @h : StaticArray(UInt32, 8)
        @buf : StaticArray(UInt8, 64)
        @buf_len : Int32
        @total_len : UInt64

        def initialize
          @h = StaticArray[
            0x6a09e667_u32, 0xbb67ae85_u32, 0x3c6ef372_u32, 0xa54ff53a_u32,
            0x510e527f_u32, 0x9b05688c_u32, 0x1f83d9ab_u32, 0x5be0cd19_u32,
          ]
          @buf = uninitialized StaticArray(UInt8, 64)
          @buf_len = 0
          @total_len = 0_u64
        end

        def update(data : Bytes) : Nil
          ptr = data.to_unsafe
          len = data.size
          @total_len &+= len.to_u64
          offset = 0

          if @buf_len > 0
            space = 64 - @buf_len
            if len < space
              (@buf.to_unsafe + @buf_len).copy_from(ptr, len)
              @buf_len += len
              return
            end
            (@buf.to_unsafe + @buf_len).copy_from(ptr, space)
            compress(@buf.to_unsafe)
            @buf_len = 0
            offset = space
          end

          while offset + 64 <= len
            compress(ptr + offset)
            offset += 64
          end

          rem = len - offset
          if rem > 0
            @buf.to_unsafe.copy_from(ptr + offset, rem)
            @buf_len = rem
          end
        end

        def final_into(out_digest : Bytes) : Nil
          bit_len = @total_len &* 8_u64
          @buf[@buf_len] = 0x80_u8
          @buf_len += 1

          if @buf_len > 56
            while @buf_len < 64
              @buf[@buf_len] = 0_u8
              @buf_len += 1
            end
            compress(@buf.to_unsafe)
            @buf_len = 0
          end

          while @buf_len < 56
            @buf[@buf_len] = 0_u8
            @buf_len += 1
          end

          8.times do |i|
            @buf[56 + i] = ((bit_len >> ((7 - i) * 8)) & 0xff_u64).to_u8
          end
          compress(@buf.to_unsafe)

          8.times do |i|
            word = @h[i]
            base = i * 4
            out_digest[base] = ((word >> 24) & 0xff_u32).to_u8
            out_digest[base + 1] = ((word >> 16) & 0xff_u32).to_u8
            out_digest[base + 2] = ((word >> 8) & 0xff_u32).to_u8
            out_digest[base + 3] = (word & 0xff_u32).to_u8
          end
        end

        private def compress(block : Pointer(UInt8)) : Nil
          w = uninitialized StaticArray(UInt32, 64)
          16.times do |i|
            j = i * 4
            w[i] = (block[j].to_u32 << 24) |
                   (block[j + 1].to_u32 << 16) |
                   (block[j + 2].to_u32 << 8) |
                   block[j + 3].to_u32
          end

          i = 16
          while i < 64
            w15 = w[i - 15]
            s0 = ((w15 >> 7) | (w15 << 25)) ^ ((w15 >> 18) | (w15 << 14)) ^ (w15 >> 3)
            w2 = w[i - 2]
            s1 = ((w2 >> 17) | (w2 << 15)) ^ ((w2 >> 19) | (w2 << 13)) ^ (w2 >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            i += 1
          end

          a = @h[0]
          b = @h[1]
          c = @h[2]
          d = @h[3]
          e = @h[4]
          f = @h[5]
          g = @h[6]
          hh = @h[7]

          k_ptr = K.to_unsafe
          i = 0
          while i < 64
            s1 = ((e >> 6) | (e << 26)) ^ ((e >> 11) | (e << 21)) ^ ((e >> 25) | (e << 7))
            ch = (e & f) ^ ((~e) & g)
            temp1 = hh &+ s1 &+ ch &+ k_ptr[i] &+ w[i]
            s0 = ((a >> 2) | (a << 30)) ^ ((a >> 13) | (a << 19)) ^ ((a >> 22) | (a << 10))
            maj = (a & b) ^ (a & c) ^ (b & c)
            temp2 = s0 &+ maj

            hh = g
            g = f
            f = e
            e = d &+ temp1
            d = c
            c = b
            b = a
            a = temp1 &+ temp2
            i += 1
          end

          @h[0] = @h[0] &+ a
          @h[1] = @h[1] &+ b
          @h[2] = @h[2] &+ c
          @h[3] = @h[3] &+ d
          @h[4] = @h[4] &+ e
          @h[5] = @h[5] &+ f
          @h[6] = @h[6] &+ g
          @h[7] = @h[7] &+ hh
        end
      end

      class Stream
        def initialize
          @ctx = Context.new
        end

        def update(data : Bytes) : self
          @ctx.update(data)
          self
        end

        def final : Bytes
          out_buf = Bytes.new(32)
          @ctx.final_into(out_buf)
          out_buf
        end

        def hexfinal : String
          raw = uninitialized StaticArray(UInt8, 32)
          @ctx.final_into(raw.to_slice)
          CryptoPrimitives.bytes_to_hex(raw.to_slice)
        end
      end

      def self.digest_into(data : Bytes, out_digest : Bytes) : Nil
        ctx = Context.new
        ctx.update(data)
        ctx.final_into(out_digest)
      end

      def self.digest(data : Bytes | String) : Bytes
        out_buf = Bytes.new(32)
        digest_into(data.to_slice, out_buf)
        out_buf
      end

      def self.hexdigest(data : Bytes | String) : String
        raw = uninitialized StaticArray(UInt8, 32)
        digest_into(data.to_slice, raw.to_slice)
        CryptoPrimitives.bytes_to_hex(raw.to_slice)
      end
    end

    # RFC 2104 HMAC-SHA256 using stack-allocated buffers (zero heap allocations
    # for `sha256_into`).
    module HMAC
      def self.sha256_into(key : Bytes, data : Bytes, out_digest : Bytes) : Nil
        k_pad = StaticArray(UInt8, 64).new(0_u8)
        if key.size > 64
          SHA256.digest_into(key, k_pad.to_slice[0, 32])
        elsif key.size > 0
          k_pad.to_unsafe.copy_from(key.to_unsafe, key.size)
        end

        ipad = uninitialized StaticArray(UInt8, 64)
        opad = uninitialized StaticArray(UInt8, 64)
        64.times do |i|
          b = k_pad[i]
          ipad[i] = b ^ 0x36_u8
          opad[i] = b ^ 0x5c_u8
        end

        inner_digest = uninitialized StaticArray(UInt8, 32)
        inner = SHA256::Context.new
        inner.update(ipad.to_slice)
        inner.update(data)
        inner.final_into(inner_digest.to_slice)

        outer = SHA256::Context.new
        outer.update(opad.to_slice)
        outer.update(inner_digest.to_slice)
        outer.final_into(out_digest)
      end

      def self.sha256(key : Bytes | String, data : Bytes | String) : Bytes
        out_buf = Bytes.new(32)
        sha256_into(key.to_slice, data.to_slice, out_buf)
        out_buf
      end

      def self.sha256_hex(key : Bytes | String, data : Bytes | String) : String
        raw = uninitialized StaticArray(UInt8, 32)
        sha256_into(key.to_slice, data.to_slice, raw.to_slice)
        CryptoPrimitives.bytes_to_hex(raw.to_slice)
      end

      def self.sha1_into(key : Bytes, data : Bytes, out_digest : Bytes) : Nil
        k_pad = StaticArray(UInt8, 64).new(0_u8)
        if key.size > 64
          kh = SHA1.digest(key)
          kh.copy_to(k_pad.to_slice)
        else
          key.copy_to(k_pad.to_slice)
        end

        ipad = uninitialized StaticArray(UInt8, 64)
        opad = uninitialized StaticArray(UInt8, 64)
        64.times do |i|
          b = k_pad[i]
          ipad[i] = b ^ 0x36_u8
          opad[i] = b ^ 0x5c_u8
        end

        inner_buf = Bytes.new(64 + data.size)
        ipad.to_slice.copy_to(inner_buf)
        data.copy_to(inner_buf + 64)
        inner_digest = SHA1.digest(inner_buf)

        outer_buf = uninitialized StaticArray(UInt8, 84)
        opad.to_slice.copy_to(outer_buf.to_slice)
        inner_digest.copy_to(outer_buf.to_slice + 64)
        SHA1.digest(outer_buf.to_slice).copy_to(out_digest)
      end

      def self.sha1(key : Bytes | String, data : Bytes | String) : Bytes
        out_buf = Bytes.new(20)
        sha1_into(key.to_slice, data.to_slice, out_buf)
        out_buf
      end
    end

    # FIPS-197 AES-256 + NIST SP 800-38D GCM (96-bit IV, 128-bit tag).
    module AES256GCM
      SBOX = StaticArray[
        0x63_u8, 0x7c_u8, 0x77_u8, 0x7b_u8, 0xf2_u8, 0x6b_u8, 0x6f_u8, 0xc5_u8,
        0x30_u8, 0x01_u8, 0x67_u8, 0x2b_u8, 0xfe_u8, 0xd7_u8, 0xab_u8, 0x76_u8,
        0xca_u8, 0x82_u8, 0xc9_u8, 0x7d_u8, 0xfa_u8, 0x59_u8, 0x47_u8, 0xf0_u8,
        0xad_u8, 0xd4_u8, 0xa2_u8, 0xaf_u8, 0x9c_u8, 0xa4_u8, 0x72_u8, 0xc0_u8,
        0xb7_u8, 0xfd_u8, 0x93_u8, 0x26_u8, 0x36_u8, 0x3f_u8, 0xf7_u8, 0xcc_u8,
        0x34_u8, 0xa5_u8, 0xe5_u8, 0xf1_u8, 0x71_u8, 0xd8_u8, 0x31_u8, 0x15_u8,
        0x04_u8, 0xc7_u8, 0x23_u8, 0xc3_u8, 0x18_u8, 0x96_u8, 0x05_u8, 0x9a_u8,
        0x07_u8, 0x12_u8, 0x80_u8, 0xe2_u8, 0xeb_u8, 0x27_u8, 0xb2_u8, 0x75_u8,
        0x09_u8, 0x83_u8, 0x2c_u8, 0x1a_u8, 0x1b_u8, 0x6e_u8, 0x5a_u8, 0xa0_u8,
        0x52_u8, 0x3b_u8, 0xd6_u8, 0xb3_u8, 0x29_u8, 0xe3_u8, 0x2f_u8, 0x84_u8,
        0x53_u8, 0xd1_u8, 0x00_u8, 0xed_u8, 0x20_u8, 0xfc_u8, 0xb1_u8, 0x5b_u8,
        0x6a_u8, 0xcb_u8, 0xbe_u8, 0x39_u8, 0x4a_u8, 0x4c_u8, 0x58_u8, 0xcf_u8,
        0xd0_u8, 0xef_u8, 0xaa_u8, 0xfb_u8, 0x43_u8, 0x4d_u8, 0x33_u8, 0x85_u8,
        0x45_u8, 0xf9_u8, 0x02_u8, 0x7f_u8, 0x50_u8, 0x3c_u8, 0x9f_u8, 0xa8_u8,
        0x51_u8, 0xa3_u8, 0x40_u8, 0x8f_u8, 0x92_u8, 0x9d_u8, 0x38_u8, 0xf5_u8,
        0xbc_u8, 0xb6_u8, 0xda_u8, 0x21_u8, 0x10_u8, 0xff_u8, 0xf3_u8, 0xd2_u8,
        0xcd_u8, 0x0c_u8, 0x13_u8, 0xec_u8, 0x5f_u8, 0x97_u8, 0x44_u8, 0x17_u8,
        0xc4_u8, 0xa7_u8, 0x7e_u8, 0x3d_u8, 0x64_u8, 0x5d_u8, 0x19_u8, 0x73_u8,
        0x60_u8, 0x81_u8, 0x4f_u8, 0xdc_u8, 0x22_u8, 0x2a_u8, 0x90_u8, 0x88_u8,
        0x46_u8, 0xee_u8, 0xb8_u8, 0x14_u8, 0xde_u8, 0x5e_u8, 0x0b_u8, 0xdb_u8,
        0xe0_u8, 0x32_u8, 0x3a_u8, 0x0a_u8, 0x49_u8, 0x06_u8, 0x24_u8, 0x5c_u8,
        0xc2_u8, 0xd3_u8, 0xac_u8, 0x62_u8, 0x91_u8, 0x95_u8, 0xe4_u8, 0x79_u8,
        0xe7_u8, 0xc8_u8, 0x37_u8, 0x6d_u8, 0x8d_u8, 0xd5_u8, 0x4e_u8, 0xa9_u8,
        0x6c_u8, 0x56_u8, 0xf4_u8, 0xea_u8, 0x65_u8, 0x7a_u8, 0xae_u8, 0x08_u8,
        0xba_u8, 0x78_u8, 0x25_u8, 0x2e_u8, 0x1c_u8, 0xa6_u8, 0xb4_u8, 0xc6_u8,
        0xe8_u8, 0xdd_u8, 0x74_u8, 0x1f_u8, 0x4b_u8, 0xbd_u8, 0x8b_u8, 0x8a_u8,
        0x70_u8, 0x3e_u8, 0xb5_u8, 0x66_u8, 0x48_u8, 0x03_u8, 0xf6_u8, 0x0e_u8,
        0x61_u8, 0x35_u8, 0x57_u8, 0xb9_u8, 0x86_u8, 0xc1_u8, 0x1d_u8, 0x9e_u8,
        0xe1_u8, 0xf8_u8, 0x98_u8, 0x11_u8, 0x69_u8, 0xd9_u8, 0x8e_u8, 0x94_u8,
        0x9b_u8, 0x1e_u8, 0x87_u8, 0xe9_u8, 0xce_u8, 0x55_u8, 0x28_u8, 0xdf_u8,
        0x8c_u8, 0xa1_u8, 0x89_u8, 0x0d_u8, 0xbf_u8, 0xe6_u8, 0x42_u8, 0x68_u8,
        0x41_u8, 0x99_u8, 0x2d_u8, 0x0f_u8, 0xb0_u8, 0x54_u8, 0xbb_u8, 0x16_u8,
      ]

      RCON = StaticArray[
        0x00_u8, 0x01_u8, 0x02_u8, 0x04_u8, 0x08_u8, 0x10_u8, 0x20_u8, 0x40_u8,
      ]

      def self.encrypt(key : Bytes, iv : Bytes, plaintext : Bytes, aad : Bytes = Bytes.empty) : {Bytes, Bytes}
        rk = expand_key(key)
        h = hash_subkey(rk)
        j0 = build_j0(iv)

        ciphertext = Bytes.new(plaintext.size)
        gctr(rk, j0, plaintext, ciphertext)

        tag = Bytes.new(16)
        compute_tag(rk, h, j0, aad, ciphertext, tag)
        {ciphertext, tag}
      end

      def self.decrypt(key : Bytes, iv : Bytes, ciphertext : Bytes, tag : Bytes, aad : Bytes = Bytes.empty) : Bytes?
        return nil unless tag.size == 16
        rk = expand_key(key)
        h = hash_subkey(rk)
        j0 = build_j0(iv)

        expected_tag = uninitialized StaticArray(UInt8, 16)
        compute_tag(rk, h, j0, aad, ciphertext, expected_tag.to_slice)
        return nil unless ::Crypto::Subtle.constant_time_compare(expected_tag.to_slice, tag)

        plaintext = Bytes.new(ciphertext.size)
        gctr(rk, j0, ciphertext, plaintext)
        plaintext
      end

      private def self.sub_word(w : UInt32) : UInt32
        sb = SBOX.to_unsafe
        (sb[(w >> 24) & 0xff_u32].to_u32 << 24) |
          (sb[(w >> 16) & 0xff_u32].to_u32 << 16) |
          (sb[(w >> 8) & 0xff_u32].to_u32 << 8) |
          sb[w & 0xff_u32].to_u32
      end

      private def self.expand_key(key : Bytes) : StaticArray(UInt32, 60)
        w = uninitialized StaticArray(UInt32, 60)
        8.times do |i|
          j = i * 4
          w[i] = (key[j].to_u32 << 24) |
                 (key[j + 1].to_u32 << 16) |
                 (key[j + 2].to_u32 << 8) |
                 key[j + 3].to_u32
        end
        i = 8
        while i < 60
          temp = w[i - 1]
          rem = i & 7
          if rem == 0
            rot = (temp << 8) | (temp >> 24)
            temp = sub_word(rot) ^ (RCON[i >> 3].to_u32 << 24)
          elsif rem == 4
            temp = sub_word(temp)
          end
          w[i] = w[i - 8] ^ temp
          i += 1
        end
        w
      end

      private def self.xtime(b : UInt8) : UInt8
        hi = b >> 7
        (b << 1) ^ ((0_u8 &- hi) & 0x1b_u8)
      end

      private def self.add_round_key(s : Pointer(UInt8), rk : Pointer(UInt32), round : Int32) : Nil
        base = round * 4
        4.times do |c|
          w = rk[base + c]
          idx = c * 4
          s[idx] ^= ((w >> 24) & 0xff_u32).to_u8
          s[idx + 1] ^= ((w >> 16) & 0xff_u32).to_u8
          s[idx + 2] ^= ((w >> 8) & 0xff_u32).to_u8
          s[idx + 3] ^= (w & 0xff_u32).to_u8
        end
      end

      private def self.encrypt_block(rk : StaticArray(UInt32, 60), input : Pointer(UInt8), output : Pointer(UInt8)) : Nil
        s = uninitialized StaticArray(UInt8, 16)
        s.to_unsafe.copy_from(input, 16)
        sp = s.to_unsafe
        rkp = rk.to_unsafe
        sb = SBOX.to_unsafe

        add_round_key(sp, rkp, 0)

        round = 1
        while round <= 14
          # SubBytes
          16.times { |i| sp[i] = sb[sp[i]] }

          # ShiftRows (column-major layout: col c has indices 4c, 4c+1, 4c+2, 4c+3)
          t = sp[1]; sp[1] = sp[5]; sp[5] = sp[9]; sp[9] = sp[13]; sp[13] = t
          t = sp[2]; sp[2] = sp[10]; sp[10] = t
          t = sp[6]; sp[6] = sp[14]; sp[14] = t
          t = sp[15]; sp[15] = sp[11]; sp[11] = sp[7]; sp[7] = sp[3]; sp[3] = t

          # MixColumns (all rounds except the final round 14)
          if round < 14
            4.times do |c|
              i = c * 4
              a0 = sp[i]; a1 = sp[i + 1]; a2 = sp[i + 2]; a3 = sp[i + 3]
              xor_all = a0 ^ a1 ^ a2 ^ a3
              sp[i] = a0 ^ xor_all ^ xtime(a0 ^ a1)
              sp[i + 1] = a1 ^ xor_all ^ xtime(a1 ^ a2)
              sp[i + 2] = a2 ^ xor_all ^ xtime(a2 ^ a3)
              sp[i + 3] = a3 ^ xor_all ^ xtime(a3 ^ a0)
            end
          end

          add_round_key(sp, rkp, round)
          round += 1
        end

        output.copy_from(sp, 16)
      end

      private def self.build_j0(iv : Bytes) : StaticArray(UInt8, 16)
        j0 = StaticArray(UInt8, 16).new(0_u8)
        j0.to_unsafe.copy_from(iv.to_unsafe, 12)
        j0[15] = 1_u8
        j0
      end

      private def self.inc32(ctr : Pointer(UInt8)) : Nil
        val = (ctr[12].to_u32 << 24) | (ctr[13].to_u32 << 16) | (ctr[14].to_u32 << 8) | ctr[15].to_u32
        val &+= 1_u32
        ctr[12] = ((val >> 24) & 0xff_u32).to_u8
        ctr[13] = ((val >> 16) & 0xff_u32).to_u8
        ctr[14] = ((val >> 8) & 0xff_u32).to_u8
        ctr[15] = (val & 0xff_u32).to_u8
      end

      private def self.gctr(rk : StaticArray(UInt32, 60), j0 : StaticArray(UInt8, 16), input : Bytes, output : Bytes) : Nil
        return if input.empty?
        ctr = j0
        keystream = uninitialized StaticArray(UInt8, 16)
        offset = 0
        size = input.size
        while offset < size
          inc32(ctr.to_unsafe)
          encrypt_block(rk, ctr.to_unsafe, keystream.to_unsafe)
          n = size - offset
          n = 16 if n > 16
          n.times do |i|
            output[offset + i] = input[offset + i] ^ keystream[i]
          end
          offset += n
        end
      end

      private def self.read_be64(ptr : Pointer(UInt8)) : UInt64
        (ptr[0].to_u64 << 56) | (ptr[1].to_u64 << 48) | (ptr[2].to_u64 << 40) | (ptr[3].to_u64 << 32) |
          (ptr[4].to_u64 << 24) | (ptr[5].to_u64 << 16) | (ptr[6].to_u64 << 8) | ptr[7].to_u64
      end

      private def self.hash_subkey(rk : StaticArray(UInt32, 60)) : {UInt64, UInt64}
        zero = StaticArray(UInt8, 16).new(0_u8)
        h_bytes = uninitialized StaticArray(UInt8, 16)
        encrypt_block(rk, zero.to_unsafe, h_bytes.to_unsafe)
        {read_be64(h_bytes.to_unsafe), read_be64(h_bytes.to_unsafe + 8)}
      end

      private def self.gf128_mul(x_hi : UInt64, x_lo : UInt64, y_hi : UInt64, y_lo : UInt64) : {UInt64, UInt64}
        z_hi = 0_u64
        z_lo = 0_u64
        v_hi = y_hi
        v_lo = y_lo

        64.times do |i|
          mask = 0_u64 &- ((x_hi >> (63 - i)) & 1_u64)
          z_hi ^= v_hi & mask
          z_lo ^= v_lo & mask
          lsb = v_lo & 1_u64
          v_lo = (v_lo >> 1) | (v_hi << 63)
          v_hi = (v_hi >> 1) ^ ((0_u64 &- lsb) & 0xe100000000000000_u64)
        end
        64.times do |i|
          mask = 0_u64 &- ((x_lo >> (63 - i)) & 1_u64)
          z_hi ^= v_hi & mask
          z_lo ^= v_lo & mask
          lsb = v_lo & 1_u64
          v_lo = (v_lo >> 1) | (v_hi << 63)
          v_hi = (v_hi >> 1) ^ ((0_u64 &- lsb) & 0xe100000000000000_u64)
        end
        {z_hi, z_lo}
      end

      private def self.ghash_update(x_hi : UInt64, x_lo : UInt64, h_hi : UInt64, h_lo : UInt64, data : Bytes) : {UInt64, UInt64}
        offset = 0
        size = data.size
        while offset + 16 <= size
          b_hi = read_be64(data.to_unsafe + offset)
          b_lo = read_be64(data.to_unsafe + offset + 8)
          x_hi, x_lo = gf128_mul(x_hi ^ b_hi, x_lo ^ b_lo, h_hi, h_lo)
          offset += 16
        end
        rem = size - offset
        if rem > 0
          pad = StaticArray(UInt8, 16).new(0_u8)
          pad.to_unsafe.copy_from(data.to_unsafe + offset, rem)
          b_hi = read_be64(pad.to_unsafe)
          b_lo = read_be64(pad.to_unsafe + 8)
          x_hi, x_lo = gf128_mul(x_hi ^ b_hi, x_lo ^ b_lo, h_hi, h_lo)
        end
        {x_hi, x_lo}
      end

      private def self.compute_tag(rk : StaticArray(UInt32, 60), h : {UInt64, UInt64}, j0 : StaticArray(UInt8, 16),
                                   aad : Bytes, ciphertext : Bytes, out_tag : Bytes) : Nil
        h_hi, h_lo = h
        x_hi = 0_u64
        x_lo = 0_u64
        x_hi, x_lo = ghash_update(x_hi, x_lo, h_hi, h_lo, aad) unless aad.empty?
        x_hi, x_lo = ghash_update(x_hi, x_lo, h_hi, h_lo, ciphertext) unless ciphertext.empty?
        x_hi, x_lo = gf128_mul(x_hi ^ (aad.size.to_u64 &* 8_u64), x_lo ^ (ciphertext.size.to_u64 &* 8_u64), h_hi, h_lo)

        s0 = uninitialized StaticArray(UInt8, 16)
        encrypt_block(rk, j0.to_unsafe, s0.to_unsafe)
        t_hi = x_hi ^ read_be64(s0.to_unsafe)
        t_lo = x_lo ^ read_be64(s0.to_unsafe + 8)

        8.times do |i|
          out_tag[i] = ((t_hi >> ((7 - i) * 8)) & 0xff_u64).to_u8
          out_tag[8 + i] = ((t_lo >> ((7 - i) * 8)) & 0xff_u64).to_u8
        end
      end
    end

    # FIPS 180-4 SHA-1 using stack-allocated state (used for WebSocket
    # RFC 6455 handshake and TOTP without linking libcrypto).
    module SHA1
      struct Context
        @h : StaticArray(UInt32, 5)
        @buf : StaticArray(UInt8, 64)
        @buf_len : Int32
        @total_len : UInt64

        def initialize
          @h = StaticArray[
            0x67452301_u32, 0xefcdab89_u32, 0x98badcfe_u32,
            0x10325476_u32, 0xc3d2e1f0_u32,
          ]
          @buf = uninitialized StaticArray(UInt8, 64)
          @buf_len = 0
          @total_len = 0_u64
        end

        def update(data : Bytes) : Nil
          ptr = data.to_unsafe
          len = data.size
          @total_len &+= len.to_u64
          offset = 0

          if @buf_len > 0
            space = 64 - @buf_len
            if len < space
              (@buf.to_unsafe + @buf_len).copy_from(ptr, len)
              @buf_len += len
              return
            end
            (@buf.to_unsafe + @buf_len).copy_from(ptr, space)
            compress(@buf.to_unsafe)
            @buf_len = 0
            offset = space
          end

          while offset + 64 <= len
            compress(ptr + offset)
            offset += 64
          end

          rem = len - offset
          if rem > 0
            @buf.to_unsafe.copy_from(ptr + offset, rem)
            @buf_len = rem
          end
        end

        def final_into(out_digest : Bytes) : Nil
          bit_len = @total_len &* 8_u64
          @buf[@buf_len] = 0x80_u8
          @buf_len += 1

          if @buf_len > 56
            while @buf_len < 64
              @buf[@buf_len] = 0_u8
              @buf_len += 1
            end
            compress(@buf.to_unsafe)
            @buf_len = 0
          end

          while @buf_len < 56
            @buf[@buf_len] = 0_u8
            @buf_len += 1
          end

          8.times do |i|
            @buf[56 + i] = ((bit_len >> ((7 - i) * 8)) & 0xff_u64).to_u8
          end
          compress(@buf.to_unsafe)

          5.times do |i|
            word = @h[i]
            base = i * 4
            out_digest[base] = ((word >> 24) & 0xff_u32).to_u8
            out_digest[base + 1] = ((word >> 16) & 0xff_u32).to_u8
            out_digest[base + 2] = ((word >> 8) & 0xff_u32).to_u8
            out_digest[base + 3] = (word & 0xff_u32).to_u8
          end
        end

        private def compress(block : Pointer(UInt8)) : Nil
          w = uninitialized StaticArray(UInt32, 80)
          16.times do |i|
            j = i * 4
            w[i] = (block[j].to_u32 << 24) |
                   (block[j + 1].to_u32 << 16) |
                   (block[j + 2].to_u32 << 8) |
                   block[j + 3].to_u32
          end

          i = 16
          while i < 80
            v = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]
            w[i] = (v << 1) | (v >> 31)
            i += 1
          end

          a = @h[0]
          b = @h[1]
          c = @h[2]
          d = @h[3]
          e = @h[4]

          i = 0
          while i < 80
            if i < 20
              f = (b & c) | ((~b) & d)
              k = 0x5a827999_u32
            elsif i < 40
              f = b ^ c ^ d
              k = 0x6ed9eba1_u32
            elsif i < 60
              f = (b & c) | (b & d) | (c & d)
              k = 0x8f1bbcdc_u32
            else
              f = b ^ c ^ d
              k = 0xca62c1d6_u32
            end
            temp = ((a << 5) | (a >> 27)) &+ f &+ e &+ k &+ w[i]
            e = d
            d = c
            c = (b << 30) | (b >> 2)
            b = a
            a = temp
            i += 1
          end

          @h[0] = @h[0] &+ a
          @h[1] = @h[1] &+ b
          @h[2] = @h[2] &+ c
          @h[3] = @h[3] &+ d
          @h[4] = @h[4] &+ e
        end
      end

      def self.digest_into(data : Bytes, out_digest : Bytes) : Nil
        ctx = Context.new
        ctx.update(data)
        ctx.final_into(out_digest)
      end

      def self.digest(data : Bytes | String) : Bytes
        out_buf = Bytes.new(20)
        digest_into(data.to_slice, out_buf)
        out_buf
      end

      def self.hexdigest(data : Bytes | String) : String
        raw = uninitialized StaticArray(UInt8, 20)
        digest_into(data.to_slice, raw.to_slice)
        CryptoPrimitives.bytes_to_hex(raw.to_slice)
      end
    end

    def self.bytes_to_hex(bytes : Bytes) : String
      hex = "0123456789abcdef".to_unsafe
      len = bytes.size * 2
      String.new(len) do |buf|
        i = 0
        bytes.each do |b|
          buf[i] = hex[b >> 4]
          buf[i + 1] = hex[b & 0x0f]
          i += 2
        end
        {len, len}
      end
    end
  end
end
