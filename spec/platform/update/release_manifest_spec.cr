# spec-external-ok: 仅断言 release_manifest.rb 生成的 GitHub Release 资产 URL 字符串格式，不发起任何网络请求
require "spec"
require "base64"
require "digest/sha256"
require "file_utils"
require "json"
require "../../../src/platform/update/manifest"
require "../../../src/platform/update/ed25519"

WP5_ROOT = File.expand_path("../../..", __DIR__)

def wp5_run_manifest(tmp : String, args : Array(String)) : {Int32, String, String}
  script = File.join(WP5_ROOT, "scripts", "release_manifest.rb")
  stdout_buf = IO::Memory.new
  stderr_buf = IO::Memory.new
  status = Process.run("ruby", [script] + args, chdir: tmp, output: stdout_buf, error: stderr_buf)
  {status.exit_code, stdout_buf.to_s, stderr_buf.to_s}
end

def wp5_fixture(tmp : String, version : String = "0.11.0") : Nil
  File.write(File.join(tmp, "version.cr"), "module Sebas\n  VERSION = \"#{version}\"\nend\n")
  FileUtils.mkdir_p(File.join(tmp, "dist"))
  File.write(File.join(tmp, "dist", "sebas-linux-x86_64.tar.gz"), "linux-asset-bytes")
  File.write(File.join(tmp, "dist", "sebas-windows-x86_64.zip"), "windows-asset-bytes")
  File.write(File.join(tmp, "dist", "sebas-linux-x86_64.tar.gz.sha256"), "ignored\n")
end

def wp5_args(tag : String, schema : Int32 = 26, rollback : String = "", key_id : String = "ed25519:wp5") : Array(String)
  ["--tag", tag, "--version-file", "version.cr", "--assets-dir", "dist",
   "--repo", "ShiningRay/sebas", "--key-id", key_id,
   "--target-schema", schema.to_s, "--rollback-ok-to", rollback,
   "--out", "dist/sebas-update-manifest.json"]
end

module Sebas
  module Platform
    module Update
      describe "release update manifest generator (M13-WP5 #1145, §10 / E16)" do
        it "generates a closed-set manifest with measured asset size/sha256/url and verifies with a fixture key" do
          tmp = Path[Dir.tempdir, "sebas-wp5-manifest", Random::Secure.hex(6)]
          FileUtils.mkdir_p(tmp)
          begin
            wp5_fixture(tmp.to_s, "0.11.0")
            code, _, _ = wp5_run_manifest(tmp.to_s, wp5_args("v0.11.0"))
            code.should eq(0)
            raw = File.read(File.join(tmp, "dist", "sebas-update-manifest.json"))
            parsed = JSON.parse(raw)
            parsed["schema_version"].as_i.should eq(1)
            parsed["protocol"].as_i.should eq(1)
            parsed["version"].as_s.should eq("0.11.0")
            parsed["channel"].as_s.should eq("stable")
            parsed["key_id"].as_s.should eq("ed25519:wp5")
            parsed["alg"].as_s.should eq("ed25519")
            parsed["db"]["target_schema"].as_i.should eq(26)
            parsed["db"]["rollback_ok_to"].as_a.should be_empty
            assets = parsed["assets"].as_a
            assets.size.should eq(2)
            linux = assets.find { |a| a["platform"].as_s == "linux_x86_64" }.should_not be_nil
            linux["name"].as_s.should eq("sebas-linux-x86_64.tar.gz")
            linux["url"].as_s.should eq("https://github.com/ShiningRay/sebas/releases/download/v0.11.0/sebas-linux-x86_64.tar.gz")
            linux["size"].as_i.should eq("linux-asset-bytes".bytesize)
            linux["sha256"].as_s.should eq(Digest::SHA256.hexdigest("linux-asset-bytes"))
            windows = assets.find { |a| a["platform"].as_s == "windows_x86_64" }.should_not be_nil
            windows["name"].as_s.should eq("sebas-windows-x86_64.zip")
            windows["sha256"].as_s.should eq(Digest::SHA256.hexdigest("windows-asset-bytes"))

            # 夹具密钥签名 → 消费侧 Manifest.verify_and_parse 通过；篡改被拒
            seed = Random::Secure.random_bytes(32)
            _, pub = Ed25519.keypair(seed)
            ring = UpdateKeyring.new({"ed25519:wp5" => Base64.strict_encode(pub)})
            sig = Base64.strict_encode(Ed25519.sign(seed, raw.to_slice))
            manifest = Manifest.verify_and_parse(raw, sig, ring)
            manifest.version.should eq("0.11.0")
            manifest.db.target_schema.should eq(26)
            manifest.assets.size.should eq(2)
            tampered = raw.sub("0.11.0", "0.12.0")
            expect_raises(UpdateError) { Manifest.verify_and_parse(tampered, sig, ring) }
          ensure
            FileUtils.rm_rf(tmp)
          end
        end

        it "fails closed on tag/version mismatch; prerelease tag sets channel prerelease; explicit rollback list" do
          tmp = Path[Dir.tempdir, "sebas-wp5-manifest", Random::Secure.hex(6)]
          FileUtils.mkdir_p(tmp)
          begin
            wp5_fixture(tmp.to_s, "0.11.0")
            code, _, err = wp5_run_manifest(tmp.to_s, wp5_args("v0.12.0"))
            code.should_not eq(0)
            err.should contain("version mismatch")

            File.write(File.join(tmp, "version.cr"), "module Sebas\n  VERSION = \"0.11.0-rc1\"\nend\n")
            code, _, _ = wp5_run_manifest(tmp.to_s, wp5_args("v0.11.0-rc1", rollback: "25,26"))
            code.should eq(0)
            parsed = JSON.parse(File.read(File.join(tmp, "dist", "sebas-update-manifest.json")))
            parsed["channel"].as_s.should eq("prerelease")
            parsed["db"]["rollback_ok_to"].as_a.map(&.as_i).should eq([25, 26])

            # 信任环预检：key_id 未内嵌 PRODUCTION → fail-closed；已内嵌 → 通过
            wp5_fixture(tmp.to_s, "0.11.0")
            ring_file = File.join(tmp, "manifest.cr")
            File.write(ring_file, "PRODUCTION = {} of String => String\n")
            code, _, err = wp5_run_manifest(tmp.to_s, wp5_args("v0.11.0") + ["--trust-ring-file", ring_file])
            code.should_not eq(0)
            err.should contain("not embedded")
            File.write(ring_file, %(PRODUCTION = {"ed25519:wp5" => "AAAA"} of String => String\n))
            code, _, _ = wp5_run_manifest(tmp.to_s, wp5_args("v0.11.0") + ["--trust-ring-file", ring_file])
            code.should eq(0)

            # 无任何已识别资产 fail-closed
            FileUtils.rm_rf(File.join(tmp, "dist"))
            FileUtils.mkdir_p(File.join(tmp, "dist"))
            code, _, err = wp5_run_manifest(tmp.to_s, wp5_args("v0.11.0"))
            code.should_not eq(0)
            err.should contain("no recognized release assets")
          ensure
            FileUtils.rm_rf(tmp)
          end
        end
      end
    end
  end
end
