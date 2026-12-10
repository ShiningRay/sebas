# spec-external-ok: iCloud 地址是待校验的 YAML 配置文本，用例只跑装配与 503/404 语义
require "spec"
require "file_utils"
require "json"
require "../../../src/platform/keys/keys"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"

# 投影写端口的 gateway 装配（M7 #645）：凭据只从 vault 读，缺失即 503 fail-closed。
private def projection_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-projection-wiring", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def projection_vault(dir : Path) : ::Sebas::Platform::Keys::EncryptedFileVault
  ::Sebas::Platform::Keys::EncryptedFileVault.open(
    dir / "secrets.vault", ::Sebas::Platform::Keys.platform_keyring)
end

private def projection_yaml(enabled : Bool) : String
  lines = [
    "agents:",
    "  main: { model: fake/chat }",
    "calendar:",
    "  projection:",
    "    enabled: #{enabled}",
  ]
  if enabled
    lines << "    targets:"
    # 块状写法：flow mapping 里的 `https://` 冒号在 macOS libyaml 会判非法（CI 实测）
    lines << "      - account: icloud"
    lines << "        base_url: https://caldav.icloud.com"
    lines << "        collection: /123/calendars/work/"
    lines << "        username: me@example.com"
  end
  lines.join("\n")
end

private def projection_gateway(dir : Path, yaml : String) : ::Sebas::Platform::CLI::Gateway
  config_path = dir / "config.yaml"
  File.write(config_path, yaml)
  config = ::Sebas::Platform::Config::Loader.from_content(yaml)
  ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path.to_s) do |_agent, _key|
    ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
  end
end

private def projection_revoke(gateway : ::Sebas::Platform::CLI::Gateway) : Int32
  admin = gateway.projection_admin
  raise "projection_admin 未装配" if admin.nil?
  status, _ = admin.handle("projections.revoke",
    ::JSON.parse(%({"batch_id": "missing-batch", "actor": "tester"})))
  status
end

describe "投影写端口的 gateway 装配（M7 #645）" do
  it "启用且凭据齐备：撤销器与写端口就位，未知批次走 404 而不是 503" do
    dir = projection_dir("ready")
    vault = projection_vault(dir)
    vault.set("calendar", "icloud", "password", "app-password")
    gateway = projection_gateway(dir, projection_yaml(true))

    gateway.projection_writer.should_not be_nil
    projection_revoke(gateway).should eq(404)
  end

  it "启用但 vault 缺凭据：不装配，撤销仍 503 fail-closed" do
    dir = projection_dir("missing")
    gateway = projection_gateway(dir, projection_yaml(true))

    gateway.projection_writer.should be_nil
    projection_revoke(gateway).should eq(503)
  end

  it "未启用：写端口保持关闭" do
    dir = projection_dir("disabled")
    gateway = projection_gateway(dir, projection_yaml(false))

    gateway.projection_writer.should be_nil
    projection_revoke(gateway).should eq(503)
  end
end
