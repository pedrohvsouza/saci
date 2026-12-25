require "spec"
require "base64"
require "../src/saci/crypto_primitives"

describe Saci::CryptoPrimitives do
  describe "SHA256" do
    it "matches FIPS 180-4 test vectors" do
      Saci::CryptoPrimitives::SHA256.hexdigest("").should eq(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
      )
      Saci::CryptoPrimitives::SHA256.hexdigest("abc").should eq(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
      )
      Saci::CryptoPrimitives::SHA256.hexdigest("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq").should eq(
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
      )
      Saci::CryptoPrimitives::SHA256.hexdigest("a" * 1000).should eq(
        "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3"
      )
    end

    it "matches single-shot when updated in arbitrary chunks" do
      msg = "The quick brown fox jumps over the lazy dog" * 7
      ctx = Saci::CryptoPrimitives::SHA256::Context.new
      bytes = msg.to_slice
      ctx.update(bytes[0, 5])
      ctx.update(bytes[5, 64])
      ctx.update(bytes[69, 63])
      ctx.update(bytes[132..])
      out_buf = Bytes.new(32)
      ctx.final_into(out_buf)
      out_buf.hexstring.should eq(Saci::CryptoPrimitives::SHA256.hexdigest(msg))
    end
  end

  describe "SHA1" do
    it "matches FIPS 180-4 and RFC 6455 WebSocket handshake vector" do
      Saci::CryptoPrimitives::SHA1.digest("").hexstring.should eq(
        "da39a3ee5e6b4b0d3255bfef95601890afd80709"
      )
      Saci::CryptoPrimitives::SHA1.digest("abc").hexstring.should eq(
        "a9993e364706816aba3e25717850c26c9cd0d89d"
      )
      # RFC 6455 Section 1.3 WebSocket Sec-WebSocket-Accept example
      Base64.strict_encode(
        Saci::CryptoPrimitives::SHA1.digest("dGhlIHNhbXBsZSBub25jZQ==258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
      ).should eq("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    end
  end

  describe "HMAC" do
    it "matches RFC 4231 test vectors" do
      # Test Case 1
      key1 = "0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b".hexbytes
      Saci::CryptoPrimitives::HMAC.sha256_hex(key1, "Hi There").should eq(
        "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
      )

      # Test Case 2
      Saci::CryptoPrimitives::HMAC.sha256_hex("Jefe", "what do ya want for nothing?").should eq(
        "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
      )

      # Test Case 3
      key3 = ("aa" * 20).hexbytes
      data3 = ("dd" * 50).hexbytes
      Saci::CryptoPrimitives::HMAC.sha256_hex(key3, data3).should eq(
        "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe"
      )

      # Test Case 6 (key > 64 bytes)
      key6 = ("aa" * 131).hexbytes
      Saci::CryptoPrimitives::HMAC.sha256_hex(key6, "Test Using Larger Than Block-Size Key - Hash Key First").should eq(
        "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"
      )
    end

    it "matches RFC 2202 HMAC-SHA1 test vectors" do
      key1 = ("0b" * 20).hexbytes
      Saci::CryptoPrimitives::HMAC.sha1(key1, "Hi There").hexstring.should eq(
        "b617318655057264e28bc0b6fb378c8ef146be00"
      )
      Saci::CryptoPrimitives::HMAC.sha1("Jefe", "what do ya want for nothing?").hexstring.should eq(
        "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79"
      )
      key6 = ("aa" * 80).hexbytes
      Saci::CryptoPrimitives::HMAC.sha1(key6, "Test Using Larger Than Block-Size Key - Hash Key First").hexstring.should eq(
        "aa4ae5e15272d00e95705637ce8a3b55ed402112"
      )
    end
  end

  describe "AES256GCM" do
    it "matches NIST SP 800-38D Test Case 13 (empty plaintext)" do
      key = ("00" * 32).hexbytes
      iv = ("00" * 12).hexbytes
      ct, tag = Saci::CryptoPrimitives::AES256GCM.encrypt(key, iv, Bytes.empty)
      ct.should eq(Bytes.empty)
      tag.hexstring.should eq("530f8afbc74536b9a963b4f1c4cb738b")
      Saci::CryptoPrimitives::AES256GCM.decrypt(key, iv, ct, tag).should eq(Bytes.empty)
    end

    it "matches NIST SP 800-38D Test Case 14 (16-byte plaintext)" do
      key = ("00" * 32).hexbytes
      iv = ("00" * 12).hexbytes
      pt = ("00" * 16).hexbytes
      ct, tag = Saci::CryptoPrimitives::AES256GCM.encrypt(key, iv, pt)
      ct.hexstring.should eq("cea7403d4d606b6e074ec5d3baf39d18")
      tag.hexstring.should eq("d0d1c8a799996bf0265b98b5d48ab919")
      Saci::CryptoPrimitives::AES256GCM.decrypt(key, iv, ct, tag).should eq(pt)
    end

    it "matches NIST SP 800-38D Test Case 15 (64-byte plaintext)" do
      key = "feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308".hexbytes
      iv = "cafebabefacedbaddecaf888".hexbytes
      pt = (
        "d9313225f88406e5a55909c5aff5269a" \
        "86a7a9531534f7da2e4c303d8a318a72" \
        "1c3c0c95956809532fcf0e2449a6b525" \
        "b16aedf5aa0de657ba637b391aafd255"
      ).hexbytes
      expected_ct = (
        "522dc1f099567d07f47f37a32a84427d" \
        "643a8cdcbfe5c0c97598a2bd2555d1aa" \
        "8cb08e48590dbb3da7b08b1056828838" \
        "c5f61e6393ba7a0abcc9f662898015ad"
      )
      ct, tag = Saci::CryptoPrimitives::AES256GCM.encrypt(key, iv, pt)
      ct.hexstring.should eq(expected_ct)
      tag.hexstring.should eq("b094dac5d93471bdec1a502270e3cc6c")
      Saci::CryptoPrimitives::AES256GCM.decrypt(key, iv, ct, tag).should eq(pt)
    end

    it "matches NIST SP 800-38D Test Case 16 (with AAD and partial final block)" do
      key = "feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308".hexbytes
      iv = "cafebabefacedbaddecaf888".hexbytes
      pt = (
        "d9313225f88406e5a55909c5aff5269a" \
        "86a7a9531534f7da2e4c303d8a318a72" \
        "1c3c0c95956809532fcf0e2449a6b525" \
        "b16aedf5aa0de657ba637b39"
      ).hexbytes
      aad = "feedfacedeadbeeffeedfacedeadbeefabaddad2".hexbytes
      expected_ct = (
        "522dc1f099567d07f47f37a32a84427d" \
        "643a8cdcbfe5c0c97598a2bd2555d1aa" \
        "8cb08e48590dbb3da7b08b1056828838" \
        "c5f61e6393ba7a0abcc9f662"
      )
      ct, tag = Saci::CryptoPrimitives::AES256GCM.encrypt(key, iv, pt, aad)
      ct.hexstring.should eq(expected_ct)
      tag.hexstring.should eq("76fc6ece0f4e1768cddf8853bb2d551b")
      Saci::CryptoPrimitives::AES256GCM.decrypt(key, iv, ct, tag, aad).should eq(pt)
    end

    it "rejects tampered ciphertext, tag, or iv" do
      key = ("11" * 32).hexbytes
      iv = ("22" * 12).hexbytes
      ct, tag = Saci::CryptoPrimitives::AES256GCM.encrypt(key, iv, "hello saci!".to_slice)

      bad_ct = ct.dup
      bad_ct[0] ^= 1_u8
      Saci::CryptoPrimitives::AES256GCM.decrypt(key, iv, bad_ct, tag).should be_nil

      bad_tag = tag.dup
      bad_tag[15] ^= 1_u8
      Saci::CryptoPrimitives::AES256GCM.decrypt(key, iv, ct, bad_tag).should be_nil

      bad_iv = iv.dup
      bad_iv[0] ^= 1_u8
      Saci::CryptoPrimitives::AES256GCM.decrypt(key, bad_iv, ct, tag).should be_nil
    end
  end
end
