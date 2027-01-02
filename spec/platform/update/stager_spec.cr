require "spec"
require "base64"
require "digest/sha256"
require "http/server"
require "file_utils"
require "../../../src/platform/update/stager"
require "../../../src/platform/update/archive"

# 编排全链（M13-WP2 #1142，self-update.md §6；E2 全链消费侧 / E4 / E5）：
# 真 HTTP 桩 + 夹具密钥签名清单 + 注入冒烟执行器。每个用例收口断言同一组
# 不变量（wp2s_clean）：不写 pending、current.json 不变、staging 清空且锁已释放。

WP2_STAGER     = ::Sebas::Platform::Update::Stager
WP2_STAGE_CODE = ::Sebas::Platform::Update::StageCode
WP2_UPD        = ::Sebas::Platform::Update

def wp2s_key : {Bytes, Bytes}
  seed = Random::Secure.random_bytes(32)
  ::Sebas::Platform::Update::Ed25519.keypair(seed)
end

def wp2s_ring(pub : Bytes) : ::Sebas::Platform::Update::UpdateKeyring
  ::Sebas::Platform::Update::UpdateKeyring.new({"ed25519:wp2" => Base64.strict_encode(pub)})
end

def wp2s_manifest(version : String, asset_name : String, url : String, size : Int32, sha : String,
                  channel : String = "stable", platform : String = "linux_x86_64") : String
  {
    "schema_version" => 1, "protocol" => 1, "version" => version, "channel" => channel,
    "key_id" => "ed25519:wp2", "alg" => "ed25519",
    "db" => {"target_schema" => 26, "rollback_ok_to" => [] of Int32},
    "assets" => [{"platform" => platform, "name" => asset_name, "url" => url,
                  "size" => size, "sha256" => sha}],
  }.to_json
end

# tar.gz 夹具（与 archive_spec 同构，独立命名以便单文件运行）。
def wp2s_tar_header(name : String, size : Int64, typeflag : Char = '0') : Bytes
  h = Bytes.new(512, 0_u8)
  nb = name.to_slice
  h[0, nb.size].copy_from(nb)
  h[100, 8].copy_from("0000755\0".to_slice)
  h[124, 12].copy_from(sprintf("%011o\0", size).to_slice)
  h[136, 12].copy_from("00000000000\0".to_slice)
  h[148, 8].copy_from("        ".to_slice)
  h[156] = typeflag.ord.to_u8
  h[257, 6].copy_from("ustar\0".to_slice)
  h[263, 2].copy_from("00".to_slice)
  sum = h.sum(&.to_i32)
  h[148, 8].copy_from(sprintf("%06o\0 ", sum).to_slice)
  h
end

def wp2s_tar_entry(name : String, data : Bytes = Bytes.empty, typeflag : Char = '0') : Bytes
  io = IO::Memory.new
  io.write(wp2s_tar_header(name, data.size.to_i64, typeflag))
  io.write(data) unless data.empty?
  pad = ((512 - (data.size % 512)) % 512)
  io.write(Bytes.new(pad, 0_u8)) if pad > 0
  io.to_slice
end

def wp2s_asset(entries : Array(Bytes)) : Bytes
  tar = IO::Memory.new
  entries.each { |e| tar.write(e) }
  tar.write(Bytes.new(1024, 0_u8))
  gz = IO::Memory.new
  Compress::Gzip::Writer.open(gz, &.write(tar.to_slice))
  gz.to_slice
end

def wp2s_good_asset : Bytes
  wp2s_asset([wp2s_tar_entry("pkg/", typeflag: '5'), wp2s_tar_entry("pkg/sebas", "binary".to_slice)])
end

class WP2Stub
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

# 一次编排测试的全部可调输入；按需覆写 manifest 文本 / sig / 资产字节 / 冒烟输出。
class WP2Fixture
  @ring : ::Sebas::Platform::Update::UpdateKeyring
  getter root : Path
  getter stub : WP2Stub
  property manifest_text : String
  property sig_text : String?
  property asset_bytes : Bytes
  property smoke_output : String
  property? smoke_ok : Bool
  property seed : Bytes

  def initialize(version : String = "0.11.0", current : String = "0.10.0", asset : Bytes = wp2s_good_asset,
                 @platform : String = "linux_x86_64", @smoke_output : String = "sebas #{version} (deadbeef)\n",
                 @smoke_ok : Bool = true)
    @seed, pub = wp2s_key
    @ring = wp2s_ring(pub)
    @asset_bytes = asset
    @manifest_text = wp2s_manifest(version, "sebas-#{@platform}.tar.gz",
      "https://asset.example.test/asset.tar.gz", asset.size.to_i32, Digest::SHA256.hexdigest(asset),
      platform: @platform)
    @sig_text = Base64.strict_encode(::Sebas::Platform::Update::Ed25519.sign(@seed, @manifest_text.to_slice))
    @root = Path[Dir.tempdir, "sebas-stager-spec", Random::Secure.hex(6)]
    FileUtils.mkdir_p(@root / "updates")
    FileUtils.mkdir_p(@root / "versions" / current)
    ::Sebas::Platform::Update::StateStore.write_current(@root, ::Sebas::Platform::Update::StateStore::CurrentState.new(
      schema_version: 1, install_id: "11111111-1111-4111-8111-111111111111", version: current,
      platform: "linux_x86_64", asset_sha256: "a" * 64, db_target_schema: 26,
      confirmed_at: "2027-01-02T00:00:00Z"))
    @stub = WP2Stub.new(routes)
  end

  def routes : Hash(String, {Int32, Bytes})
    {
      "/sebas-update-manifest.json"     => {200, @manifest_text.to_slice},
      "/sebas-update-manifest.json.sig" => {200, (@sig_text || "").to_slice},
      "/asset.tar.gz"                   => {200, @asset_bytes},
    }
  end

  # 改过 manifest 文本 / sig / 资产后重挂路由。
  def refresh_routes : Nil
    @stub.stop
    @stub = WP2Stub.new(routes)
  end

  def ring : ::Sebas::Platform::Update::UpdateKeyring
    @ring
  end

  def stager(platform : String = @platform) : ::Sebas::Platform::Update::Stager
    fetcher = ::Sebas::Platform::Update::Fetcher.new(opener: @stub.opener)
    smoke_out = @smoke_output
    smoke_ok = @smoke_ok
    ::Sebas::Platform::Update::Stager.new(
      root: @root,
      keyring: @ring,
      fetcher: fetcher,
      source: ->(_f : ::Sebas::Platform::Update::Fetcher) { ::Sebas::Platform::Update::ReleaseSource.static("https://asset.example.test") },
      smoke: ->(_exe : String) { Tuple(String, Bool).new(smoke_out, smoke_ok) },
      platform: platform)
  end

  def current_before : String?
    ::Sebas::Platform::Update::StateStore.read_current(@root).try(&.to_json)
  end

  def clean! : Nil
    FileUtils.rm_rf(@root)
    @stub.stop
  end
end

# 收口断言（负例全量、正例 pending_present）：不写 pending、current.json 不变、
# staging 清空、锁已释放。
def wp2s_clean(fx : WP2Fixture, before : String?, pending_present : Bool = false) : Nil
  ::Sebas::Platform::Update::StateStore.read_pending(fx.root).should be_nil unless pending_present
  fx.current_before.should eq(before)
  Dir.children(fx.root / "updates" / "staging").should be_empty
  Dir.exists?(fx.root / "updates" / "lock").should be_false
end

module Sebas
  module Platform
    module Update
      describe Stager do
        it "runs the full chain: verify → download → extract → smoke → versions → pending(staged)" do
          fx = WP2Fixture.new
          begin
            before = fx.current_before
            outcome = fx.stager.apply
            outcome.kind.should eq(:applied)
            pending = StateStore.read_pending(fx.root).should_not be_nil
            pending.phase.should eq("staged")
            pending.target_version.should eq("0.11.0")
            pending.asset_sha256.should eq(Digest::SHA256.hexdigest(fx.asset_bytes))
            File.file?(fx.root / "versions" / "0.11.0" / "sebas").should be_true
            File.file?(fx.root / "versions" / "0.11.0" / Stager::ASSET_SIDECAR).should be_true
            wp2s_clean(fx, before, pending_present: true)
          ensure
            fx.clean!
          end
        end

        it "rejects an unsigned manifest and leaves no residue" do
          fx = WP2Fixture.new
          begin
            before = fx.current_before
            fx.sig_text = nil
            fx.refresh_routes
            expect_raises(UpdateError, "unsigned") { fx.stager.apply }
            wp2s_clean(fx, before)
          ensure
            fx.clean!
          end
        end

        it "rejects a tampered manifest" do
          fx = WP2Fixture.new
          begin
            before = fx.current_before
            fx.manifest_text = fx.manifest_text.sub("0.11.0", "0.12.0")
            fx.refresh_routes
            expect_raises(UpdateError, "tampered") { fx.stager.apply }
            wp2s_clean(fx, before)
          ensure
            fx.clean!
          end
        end

        it "rejects a sha256 mismatch" do
          fx = WP2Fixture.new
          begin
            before = fx.current_before
            tampered = fx.asset_bytes.dup
            tampered[tampered.size - 1] ^= 0xff_u8
            fx.asset_bytes = tampered
            fx.refresh_routes
            expect_raises(UpdateError, "sha256_mismatch") { fx.stager.apply }
            wp2s_clean(fx, before)
            Dir.exists?(fx.root / "versions" / "0.11.0").should be_false
          ensure
            fx.clean!
          end
        end

        it "rejects a size mismatch" do
          fx = WP2Fixture.new
          begin
            before = fx.current_before
            fx.manifest_text = wp2s_manifest("0.11.0", "sebas-linux-x86_64.tar.gz",
              "https://asset.example.test/asset.tar.gz", fx.asset_bytes.size.to_i32 + 1,
              Digest::SHA256.hexdigest(fx.asset_bytes), platform: "linux_x86_64")
            fx.sig_text = Base64.strict_encode(Ed25519.sign(fx.seed, fx.manifest_text.to_slice))
            fx.refresh_routes
            expect_raises(UpdateError, "size_mismatch") { fx.stager.apply }
            wp2s_clean(fx, before)
          ensure
            fx.clean!
          end
        end

        it "rejects when the smoke output does not match the target version" do
          fx = WP2Fixture.new(smoke_output: "sebas 0.10.0 (old)\n")
          begin
            before = fx.current_before
            expect_raises(UpdateError, "smoke_mismatch") { fx.stager.apply }
            wp2s_clean(fx, before)
            Dir.exists?(fx.root / "versions" / "0.11.0").should be_false
          ensure
            fx.clean!
          end
        end

        it "rejects when the smoke process fails" do
          fx = WP2Fixture.new(smoke_output: "", smoke_ok: false)
          begin
            before = fx.current_before
            expect_raises(UpdateError, "smoke_failed") { fx.stager.apply }
            wp2s_clean(fx, before)
          ensure
            fx.clean!
          end
        end

        it "treats the same version as no-op without writing pending" do
          fx = WP2Fixture.new(version: "0.10.0")
          begin
            before = fx.current_before
            fx.stager.apply.kind.should eq(:no_op)
            wp2s_clean(fx, before)
          ensure
            fx.clean!
          end
        end

        it "rejects a downgrade" do
          fx = WP2Fixture.new(version: "0.9.0")
          begin
            before = fx.current_before
            expect_raises(UpdateError, "downgrade_not_allowed") { fx.stager.apply }
            wp2s_clean(fx, before)
          ensure
            fx.clean!
          end
        end

        it "rejects an asset with a traversal entry and leaves no residue" do
          evil = wp2s_asset([wp2s_tar_entry("pkg/", typeflag: '5'), wp2s_tar_entry("../evil", "x".to_slice)])
          fx = WP2Fixture.new(asset: evil)
          begin
            before = fx.current_before
            expect_raises(UpdateError, "unsafe_archive_path") { fx.stager.apply }
            wp2s_clean(fx, before)
          ensure
            fx.clean!
          end
        end

        it "requires sebas.exe and sqlite3.dll for the windows bundle" do
          exe_only = wp2s_asset([wp2s_tar_entry("pkg/", typeflag: '5'), wp2s_tar_entry("pkg/sebas.exe", "exe".to_slice)])
          fx = WP2Fixture.new(asset: exe_only, platform: "windows_x86_64")
          begin
            before = fx.current_before
            expect_raises(UpdateError, "archive_root_missing") { fx.stager.apply }
            wp2s_clean(fx, before)
          ensure
            fx.clean!
          end
        end

        it "reuses an existing versions/<semver> with the same digest (idempotent)" do
          fx = WP2Fixture.new
          begin
            before = fx.current_before
            fx.stager.apply
            first = File.read(fx.root / "versions" / "0.11.0" / Stager::ASSET_SIDECAR)
            # 幂等复用场景：已落盘但 pending 已不在非终态（如已清理/回滚到终态）。
            StateStore.clear_pending(fx.root)
            fx.stager.apply.kind.should eq(:applied)
            File.read(fx.root / "versions" / "0.11.0" / Stager::ASSET_SIDECAR).should eq(first)
            StateStore.read_pending(fx.root).try(&.phase).should eq("staged")
            wp2s_clean(fx, before, pending_present: true)
          ensure
            fx.clean!
          end
        end

        it "refuses to overwrite versions/<semver> with a different digest" do
          fx = WP2Fixture.new
          begin
            before = fx.current_before
            fx.stager.apply
            File.write(fx.root / "versions" / "0.11.0" / Stager::ASSET_SIDECAR, %({"schema_version":1,"sha256":"#{"f" * 64}","size":1,"platform":"linux_x86_64"}))
            StateStore.clear_pending(fx.root)
            expect_raises(UpdateError, "version_conflict") { fx.stager.apply }
            wp2s_clean(fx, before)
          ensure
            fx.clean!
          end
        end

        it "refuses a new apply while pending is in a non-terminal phase" do
          fx = WP2Fixture.new
          begin
            before = fx.current_before
            fx.stager.apply
            expect_raises(UpdateError, "update_in_progress") { fx.stager.apply }
            wp2s_clean(fx, before, pending_present: true)
          ensure
            fx.clean!
          end
        end
      end
    end
  end
end
