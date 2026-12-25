# spec-external-ok: 配置装载/校验用例，仅在临时目录读写本地配置
require "spec"
require "file_utils"
require "random/secure"
require "../../../src/platform/config/loader"
require "../../../src/platform/config/reload"

private def inbound_raw_reload_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-inbound-raw-config", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

module Sebas
  describe "inbound_raw 顶层配置（M12.3-WP2 #1039 E7）" do
    it "缺省值为 enabled=false / 25 MiB / 30 天，显式值与边界可装载" do
      config = Platform::Config::Loader.from_content("agents:\n  main:\n    model: fake/chat\n")
      raw = config.inbound_raw
      raw.enabled?.should be_false
      raw.enabled.should be_false
      raw.max_message_bytes.should eq(26_214_400)
      raw.retain_days.should eq(30)

      configured = Platform::Config::Loader.from_content(<<-YAML)
        inbound_raw:
          enabled: true
          max_message_bytes: 1
          retain_days: 1
        agents:
          main:
            model: fake/chat
        YAML
      configured.inbound_raw.enabled?.should be_true
      configured.inbound_raw.max_message_bytes.should eq(1)
      configured.inbound_raw.retain_days.should eq(1)

      upper = Platform::Config::Loader.from_content(<<-YAML)
        inbound_raw:
          enabled: false
          max_message_bytes: 67108864
          retain_days: 365
        agents:
          main:
            model: fake/chat
        YAML
      upper.inbound_raw.max_message_bytes.should eq(67_108_864)
      upper.inbound_raw.retain_days.should eq(365)
      upper.inbound_raw.errors.should be_empty
    end

    it "未知键/非 mapping/错误类型/越界值装载期拒绝并带字段路径" do
      cases = {
        "inbound_raw:\n  bogus: 1\n"                    => "inbound_raw.bogus unknown key",
        "inbound_raw: true\n"                           => "inbound_raw must be a mapping",
        "inbound_raw: null\n"                           => "inbound_raw must be a mapping",
        "inbound_raw:\n  enabled: \"true\"\n"           => "inbound_raw.enabled must be a boolean",
        "inbound_raw:\n  max_message_bytes: \"10\"\n"   => "inbound_raw.max_message_bytes must be an integer",
        "inbound_raw:\n  max_message_bytes: 10.0\n"     => "inbound_raw.max_message_bytes must be an integer",
        "inbound_raw:\n  max_message_bytes: 0\n"        => "inbound_raw.max_message_bytes must be in 1..67108864",
        "inbound_raw:\n  max_message_bytes: 67108865\n" => "inbound_raw.max_message_bytes must be in 1..67108864",
        "inbound_raw:\n  retain_days: false\n"          => "inbound_raw.retain_days must be an integer",
        "inbound_raw:\n  retain_days: 0\n"              => "inbound_raw.retain_days must be in 1..365",
        "inbound_raw:\n  retain_days: 366\n"            => "inbound_raw.retain_days must be in 1..365",
      }
      cases.each do |fragment, expected|
        yaml = fragment + "agents:\n  main:\n    model: fake/chat\n"
        ex = expect_raises(Platform::Config::ValidationError) do
          Platform::Config::Loader.from_content(yaml)
        end
        ex.errors.join("\n").should contain(expected)
      end
    end

    it "typed 校验同样拦截越界（Loader.validate 纯函数）" do
      config = Platform::Config::Config.from_yaml(<<-YAML)
        inbound_raw:
          max_message_bytes: 0
          retain_days: 366
        agents:
          main:
            model: fake/chat
        YAML
      errors = Platform::Config::Loader.validate(config)
      joined = errors.join("\n")
      joined.should contain("inbound_raw.max_message_bytes must be in 1..67108864")
      joined.should contain("inbound_raw.retain_days must be in 1..365")
    end

    it "热更新成功替换 inbound_raw 快照，非法候选整体拒绝并保留旧配置" do
      dir = inbound_raw_reload_dir("reload")
      path = dir / "config.yaml"
      base = <<-YAML
        agents:
          main: { model: fake/chat }
        inbound_raw:
          enabled: false
          max_message_bytes: 26214400
          retain_days: 30
        YAML
      File.write(path, base)
      applied = [] of Int32
      manager = Platform::Config::ReloadManager.new(path.to_s) do |config|
        applied << config.inbound_raw.retain_days
        Platform::Config::ApplyOutcome.new([] of String, [] of String)
      end
      manager.reload_from_file.accepted.should be_true
      current = Platform::Config::CURRENT.get.inbound_raw
      current.enabled?.should be_false
      current.retain_days.should eq(30)

      updated = base.sub("enabled: false", "enabled: true").sub("retain_days: 30", "retain_days: 7")
      manager.reload_from_content(updated).accepted.should be_true
      Platform::Config::CURRENT.get.inbound_raw.enabled?.should be_true
      Platform::Config::CURRENT.get.inbound_raw.retain_days.should eq(7)
      applied.last.should eq(7)

      bad_range = base.sub("retain_days: 30", "retain_days: 0")
      rejected = manager.reload_from_content(bad_range)
      rejected.accepted.should be_false
      rejected.errors.join("\n").should contain("inbound_raw.retain_days must be in 1..365")
      Platform::Config::CURRENT.get.inbound_raw.retain_days.should eq(7)
      Platform::Config::CURRENT.get.inbound_raw.enabled?.should be_true

      bad_key = base.sub("retain_days: 30", "mystery: 1")
      rejected_key = manager.reload_from_content(bad_key)
      rejected_key.accepted.should be_false
      rejected_key.errors.join("\n").should contain("inbound_raw.mystery unknown key")
      Platform::Config::CURRENT.get.inbound_raw.retain_days.should eq(7)
    ensure
      FileUtils.rm_rf(dir) if dir
    end
  end
end
