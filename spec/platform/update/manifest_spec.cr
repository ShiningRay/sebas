require "spec"
require "base64"
require "../../../src/platform/update/manifest"

# E2 消费侧验签（self-update.md §5.4）＋ E3 版本/渠道/降级判定（§5.5）。
# 夹具密钥运行时生成；交付证据即本文件的验签正负样本矩阵。
def fixture_key
  seed = Random::Secure.random_bytes(::Sebas::Platform::Update::Ed25519::KEY_BYTES)
  _priv, pub = ::Sebas::Platform::Update::Ed25519.keypair(seed)
  {seed, pub}
end

def manifest_json(version : String = "0.11.0", channel : String = "stable",
                  key_id : String = "ed25519:fixture", platform : String = "linux_x86_64") : String
  # NamedTuple#to_json 产出紧凑闭集 JSON；负例测试按紧凑形态做文本替换。
  {
    "schema_version" => 1, "protocol" => 1, "version" => version,
    "channel" => channel, "key_id" => key_id, "alg" => "ed25519",
    "db" => {"target_schema" => 26, "rollback_ok_to" => [] of Int32},
    "assets" => [{"platform" => platform, "name" => "sebas-#{platform}.tar.gz",
                  "url" => "https://example.invalid/a", "size" => 123,
                  "sha256" => "e" * 64}],
  }.to_json
end

def signed_bytes(json : String, seed : Bytes) : String
  Base64.strict_encode(::Sebas::Platform::Update::Ed25519.sign(seed, json.to_slice))
end

def keyring_with(pub : Bytes, key_id : String = "ed25519:fixture") : ::Sebas::Platform::Update::UpdateKeyring
  ::Sebas::Platform::Update::UpdateKeyring.new({key_id => Base64.strict_encode(pub)})
end

def signed_manifest(version : String = "0.11.0", channel : String = "stable",
                    platform : String = "linux_x86_64") : ::Sebas::Platform::Update::Manifest
  seed, pub = fixture_key
  raw = manifest_json(version: version, channel: channel, platform: platform)
  ::Sebas::Platform::Update::Manifest.verify_and_parse(raw, signed_bytes(raw, seed), keyring_with(pub))
end

module Sebas
  module Platform
    module Update
      describe Manifest do
        it "verifies then parses a well-formed signed manifest (positive)" do
          seed, pub = fixture_key
          raw = manifest_json
          manifest = Manifest.verify_and_parse(raw, signed_bytes(raw, seed), keyring_with(pub))
          manifest.version.should eq("0.11.0")
          manifest.db.target_schema.should eq(26)
          manifest.assets.size.should eq(1)
        end

        it "rejects a missing signature as unsigned" do
          _seed, pub = fixture_key
          expect_raises(UpdateError, "unsigned") do
            Manifest.verify_and_parse(manifest_json, nil, keyring_with(pub))
          end
          expect_raises(UpdateError, "unsigned") do
            Manifest.verify_and_parse(manifest_json, "", keyring_with(pub))
          end
        end

        it "rejects an unknown key_id" do
          seed, _pub = fixture_key
          empty_ring = UpdateKeyring.new({} of String => String)
          expect_raises(UpdateError, "unknown_key_id") do
            Manifest.verify_and_parse(manifest_json, signed_bytes(manifest_json, seed), empty_ring)
          end
        end

        it "rejects a signature made by a key that is not in the ring (wrong sig)" do
          _ring_seed, ring_pub = fixture_key
          other_seed = Random::Secure.random_bytes(Ed25519::KEY_BYTES)
          expect_raises(UpdateError, "tampered") do
            Manifest.verify_and_parse(manifest_json, signed_bytes(manifest_json, other_seed), keyring_with(ring_pub))
          end
        end

        it "rejects a tampered manifest whose signature was made over the original bytes" do
          seed, pub = fixture_key
          raw = manifest_json
          sig = signed_bytes(raw, seed)
          tampered = raw.sub("0.11.0", "0.12.0")
          expect_raises(UpdateError, "tampered") do
            Manifest.verify_and_parse(tampered, sig, keyring_with(pub))
          end
        end

        it "rejects malformed signature encodings as bad_signature" do
          _seed, pub = fixture_key
          raw = manifest_json
          expect_raises(UpdateError, "bad_signature") do
            Manifest.verify_and_parse(raw, "!!!not-base64!!!", keyring_with(pub))
          end
          expect_raises(UpdateError, "bad_signature") do
            Manifest.verify_and_parse(raw, Base64.strict_encode(Bytes.new(63)), keyring_with(pub))
          end
        end

        it "rejects unknown top-level fields" do
          seed, pub = fixture_key
          raw = manifest_json.sub("\"protocol\":1,", "\"protocol\":1,\"extra\":true,")
          expect_raises(UpdateError, "unknown_field") do
            Manifest.verify_and_parse(raw, signed_bytes(raw, seed), keyring_with(pub))
          end
        end

        it "rejects unknown nested fields in db and assets" do
          seed, pub = fixture_key
          raw = manifest_json.sub("\"target_schema\":26,", "\"target_schema\":26,\"hack\":1,")
          expect_raises(UpdateError, "unknown_field") do
            Manifest.verify_and_parse(raw, signed_bytes(raw, seed), keyring_with(pub))
          end
          raw2 = manifest_json.sub("\"size\":123,", "\"size\":123,\"hack\":1,")
          expect_raises(UpdateError, "unknown_field") do
            Manifest.verify_and_parse(raw2, signed_bytes(raw2, seed), keyring_with(pub))
          end
        end

        it "rejects missing required fields" do
          seed, pub = fixture_key
          raw = manifest_json.sub("\"channel\":\"stable\",", "")
          expect_raises(UpdateError, "missing_field") do
            Manifest.verify_and_parse(raw, signed_bytes(raw, seed), keyring_with(pub))
          end
        end

        it "rejects unknown schema_version/protocol/alg values" do
          seed, pub = fixture_key
          raw = manifest_json.sub("\"protocol\":1,", "\"protocol\":2,")
          expect_raises(UpdateError, "unknown_protocol") do
            Manifest.verify_and_parse(raw, signed_bytes(raw, seed), keyring_with(pub))
          end
          raw2 = manifest_json.sub("\"alg\":\"ed25519\"", "\"alg\":\"p256\"")
          expect_raises(UpdateError, "bad_signature") do
            Manifest.verify_and_parse(raw2, signed_bytes(raw2, seed), keyring_with(pub))
          end
        end

        it "rejects non-numeric semver versions" do
          seed, pub = fixture_key
          raw = manifest_json(version: "latest")
          expect_raises(UpdateError, "bad_version") do
            Manifest.verify_and_parse(raw, signed_bytes(raw, seed), keyring_with(pub))
          end
        end

        it "rejects assets outside the platform matrix" do
          seed, pub = fixture_key
          raw = manifest_json(platform: "macos_arm64")
          expect_raises(UpdateError, "unsupported_platform") do
            Manifest.verify_and_parse(raw, signed_bytes(raw, seed), keyring_with(pub))
          end
        end
      end

      describe SemVer do
        it "parses core and prerelease forms" do
          SemVer.parse("0.11.0").prerelease?.should be_false
          SemVer.parse("0.11.0-rc.1").prerelease?.should be_true
          SemVer.parse("1.2.3").major.should eq(1)
        end

        it "compares core fields only" do
          SemVer.parse("0.11.0").downgrade_of?(SemVer.parse("0.10.0")).should be_false
          SemVer.parse("0.9.0").downgrade_of?(SemVer.parse("0.10.0")).should be_true
          SemVer.parse("0.10.0").same_as?(SemVer.parse("0.10.0")).should be_true
          SemVer.parse("1.0.0").major_upgrade_of?(SemVer.parse("0.10.0")).should be_true
          SemVer.parse("0.11.0").major_upgrade_of?(SemVer.parse("0.10.0")).should be_false
        end
      end

      describe UpdateDecision do
        it "applies a newer stable patch/minor version on the same channel" do
          decision = UpdateDecision.evaluate(signed_manifest("0.11.0"), SemVer.parse("0.10.0"), "linux_x86_64", "stable")
          decision.action.should eq(UpdateDecision::Action::Apply)
          decision.asset.try(&.platform).should eq("linux_x86_64")
        end

        it "treats the same version as no-op" do
          decision = UpdateDecision.evaluate(signed_manifest("0.10.0"), SemVer.parse("0.10.0"), "linux_x86_64", "stable")
          decision.action.should eq(UpdateDecision::Action::NoOp)
        end

        it "rejects downgrades" do
          expect_raises(UpdateError, "downgrade_not_allowed") do
            UpdateDecision.evaluate(signed_manifest("0.9.0"), SemVer.parse("0.10.0"), "linux_x86_64", "stable")
          end
        end

        it "rejects prerelease by default and allows with the switch" do
          expect_raises(UpdateError, "prerelease_not_allowed") do
            UpdateDecision.evaluate(signed_manifest("0.11.0-rc.1"), SemVer.parse("0.10.0"), "linux_x86_64", "stable")
          end
          decision = UpdateDecision.evaluate(signed_manifest("0.11.0-rc.1"), SemVer.parse("0.10.0"),
            "linux_x86_64", "stable", allow_prerelease: true)
          decision.action.should eq(UpdateDecision::Action::Apply)
        end

        it "rejects major upgrades by default and allows with the switch" do
          expect_raises(UpdateError, "major_upgrade_requires_confirmation") do
            UpdateDecision.evaluate(signed_manifest("1.0.0"), SemVer.parse("0.10.0"), "linux_x86_64", "stable")
          end
          decision = UpdateDecision.evaluate(signed_manifest("1.0.0"), SemVer.parse("0.10.0"),
            "linux_x86_64", "stable", allow_major: true)
          decision.action.should eq(UpdateDecision::Action::Apply)
        end

        it "rejects channel mismatch" do
          expect_raises(UpdateError, "unsupported_channel") do
            UpdateDecision.evaluate(signed_manifest(channel: "beta"), SemVer.parse("0.10.0"), "linux_x86_64", "stable")
          end
        end

        it "rejects when no asset exists for the requesting platform" do
          expect_raises(UpdateError, "unsupported_platform") do
            UpdateDecision.evaluate(signed_manifest(platform: "linux_x86_64"), SemVer.parse("0.10.0"), "windows_x86_64", "stable")
          end
          expect_raises(UpdateError, "unsupported_platform") do
            UpdateDecision.evaluate(signed_manifest, SemVer.parse("0.10.0"), "macos_arm64", "stable")
          end
        end
      end
    end
  end
end
