require "spec"
require "../../../src/platform/update/ed25519"

module Sebas
  module Platform
    module Update
      # Ed25519 可行性落 spec（契约 §5.4）：正负样本覆盖签名往返与篡改拒绝。
      # 夹具密钥运行时生成（任意 32 字节种子），不使用生产密钥。
      describe Ed25519 do
        it "signs and verifies a roundtrip with a runtime fixture keypair" do
          seed = Random::Secure.random_bytes(Ed25519::KEY_BYTES)
          _priv, pub = Ed25519.keypair(seed)
          data = "manifest raw bytes".to_slice
          sig = Ed25519.sign(seed, data)
          sig.size.should eq(Ed25519::SIG_BYTES)
          Ed25519.verify(pub, data, sig).should be_true
        end

        it "rejects tampered data" do
          seed = Random::Secure.random_bytes(Ed25519::KEY_BYTES)
          _priv, pub = Ed25519.keypair(seed)
          sig = Ed25519.sign(seed, "original".to_slice)
          Ed25519.verify(pub, "tampered".to_slice, sig).should be_false
        end

        it "rejects a signature from a different key" do
          seed_a = Random::Secure.random_bytes(Ed25519::KEY_BYTES)
          seed_b = Random::Secure.random_bytes(Ed25519::KEY_BYTES)
          _p1, pub_a = Ed25519.keypair(seed_a)
          _p2, pub_b = Ed25519.keypair(seed_b)
          sig_b = Ed25519.sign(seed_b, "data".to_slice)
          Ed25519.verify(pub_a, "data".to_slice, sig_b).should be_false
          pub_a.should_not eq(pub_b)
        end

        it "rejects malformed key or signature sizes without raising" do
          seed = Random::Secure.random_bytes(Ed25519::KEY_BYTES)
          _priv, pub = Ed25519.keypair(seed)
          data = "data".to_slice
          Ed25519.verify(pub, data, Bytes.new(63)).should be_false
          Ed25519.verify(Bytes.new(31), data, Ed25519.sign(seed, data)).should be_false
        end
      end
    end
  end
end
