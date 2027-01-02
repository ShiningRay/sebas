require "spec"
require "base64"
require "http/server"
require "file_utils"
require "../../../src/platform/update/checker"
require "../../../src/platform/update/ed25519"
require "../../../src/platform/update/state_store"

WP4C_UPD = ::Sebas::Platform::Update

class WP4HttpStub
  @fiber : Fiber

  def initialize(routes : Hash(String, {Int32, Bytes}))
    @server = HTTP::Server.new do |context|
      status, body = routes[context.request.path]? || {404, "missing".to_slice}
      context.response.status_code = status
      context.response.write(body)
    end
    @address = @server.bind_tcp("127.0.0.1", 0)
    @fiber = spawn { @server.listen }
    while !@server.listening?
      Fiber.yield
    end
  end

  def opener : ::Sebas::Platform::Update::Fetcher::Opener
    port = @address.port
    ->(_uri : URI) : IO { TCPSocket.new("127.0.0.1", port) }
  end

  def stop : Nil
    @server.close
  end
end

def wp4c_manifest(version : String) : String
  {
    "schema_version" => 1, "protocol" => 1, "version" => version, "channel" => "stable",
    "key_id" => "ed25519:wp4", "alg" => "ed25519",
    "db" => {"target_schema" => 26, "rollback_ok_to" => [] of Int32},
    "assets" => [{"platform" => "linux_x86_64", "name" => "sebas-linux-x86_64.tar.gz",
                  "url" => "https://asset.example.test/asset.tar.gz", "size" => 1, "sha256" => "a" * 64}],
  }.to_json
end

def wp4c_checker(version : String, tamper : Bool = false, unsigned : Bool = false)
  seed = Random::Secure.random_bytes(32)
  _, pub = ::Sebas::Platform::Update::Ed25519.keypair(seed)
  ring = ::Sebas::Platform::Update::UpdateKeyring.new({"ed25519:wp4" => Base64.strict_encode(pub)})
  text = wp4c_manifest(version)
  sig = unsigned ? "".to_slice : Base64.strict_encode(::Sebas::Platform::Update::Ed25519.sign(seed, text.to_slice)).to_slice
  served = tamper ? text.sub(version, "9.9.9") : text
  stub = WP4HttpStub.new({
    "/sebas-update-manifest.json"     => {200, served.to_slice},
    "/sebas-update-manifest.json.sig" => {200, sig},
  })
  fetcher = ::Sebas::Platform::Update::Fetcher.new(opener: stub.opener)
  source = ->(_f : ::Sebas::Platform::Update::Fetcher) { ::Sebas::Platform::Update::ReleaseSource.static("https://asset.example.test") }
  {::Sebas::Platform::Update::Checker.new(fetcher, source, ring), stub}
end

module Sebas
  module Platform
    module Update
      describe "update checker (M13-WP4 #1144, §9 / E15)" do
        it "verifies the signed manifest and compares versions without writing state" do
          root = Path[Dir.tempdir, "sebas-wp4-check", Random::Secure.hex(6)]
          FileUtils.mkdir_p(root / "updates")
          StateStore.write_current(root, StateStore::CurrentState.new(
            schema_version: 1, install_id: "11111111-1111-4111-8111-111111111111", version: "0.10.0",
            platform: "linux_x86_64", asset_sha256: "a" * 64, db_target_schema: 26,
            confirmed_at: "2027-01-02T00:00:00Z"))
          before = Dir.children(root / "updates").sort
          checker, stub = wp4c_checker("0.11.0")
          begin
            outcome = checker.check("0.10.0", "stable")
            outcome.available.should be_true
            outcome.latest_version.should eq("0.11.0")
            outcome.current_version.should eq("0.10.0")
            outcome.channel.should eq("stable")

            same = checker.check("0.11.0", "stable")
            same.available.should be_false
            older = checker.check("0.12.0", "stable")
            older.available.should be_false
            # 不落盘：updates/ 目录内容不变（无 pending/versions/last_check 写入）
            Dir.children(root / "updates").sort.should eq(before)
          ensure
            stub.stop
            FileUtils.rm_rf(root)
          end
        end

        it "rejects tampered or unsigned manifests" do
          checker, stub = wp4c_checker("0.11.0", tamper: true)
          begin
            expect_raises(UpdateError) { checker.check("0.10.0") }
          ensure
            stub.stop
          end
          unsigned, stub2 = wp4c_checker("0.11.0", unsigned: true)
          begin
            expect_raises(UpdateError, "unsigned") { unsigned.check("0.10.0") }
          ensure
            stub2.stop
          end
        end
      end
    end
  end
end
