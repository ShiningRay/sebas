# spec-external-ok: 配置装载/校验用例，仅在临时目录读写本地配置
require "spec"
require "file_utils"
require "random/secure"
require "../../../src/platform/config/loader"
require "../../../src/platform/config/reload"

private def notices_cfg_reload_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-notices-config", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

module Sebas
  describe "notices 顶层配置（M12.6-WP3 #1067 E10）" do
    it "缺省值 enabled=true / 30000 / 60000 / 100 / 4096，显式下界与上界可装载" do
      config = Platform::Config::Loader.from_content("agents:\n  main:\n    model: fake/chat\n")
      notices = config.notices
      notices.enabled?.should be_true
      notices.enabled.should be_true
      notices.health_window_ms.should eq(30_000)
      notices.source_cooldown_ms.should eq(60_000)
      notices.max_targets.should eq(100)
      notices.max_body_bytes.should eq(4096)
      notices.errors.should be_empty

      lower = Platform::Config::Loader.from_content(<<-YAML)
        notices:
          enabled: false
          health_window_ms: 1000
          source_cooldown_ms: 0
          max_targets: 1
          max_body_bytes: 256
        agents:
          main:
            model: fake/chat
        YAML
      lower.notices.enabled?.should be_false
      lower.notices.health_window_ms.should eq(1000)
      lower.notices.source_cooldown_ms.should eq(0)
      lower.notices.max_targets.should eq(1)
      lower.notices.max_body_bytes.should eq(256)

      upper = Platform::Config::Loader.from_content(<<-YAML)
        notices:
          enabled: true
          health_window_ms: 300000
          source_cooldown_ms: 3600000
          max_targets: 1000
          max_body_bytes: 16384
        agents:
          main:
            model: fake/chat
        YAML
      upper.notices.health_window_ms.should eq(300_000)
      upper.notices.source_cooldown_ms.should eq(3_600_000)
      upper.notices.max_targets.should eq(1000)
      upper.notices.max_body_bytes.should eq(16_384)
      upper.notices.errors.should be_empty
    end

    it "未知键/非 mapping/错误类型/越界值装载期拒绝并带字段路径" do
      cases = {
        "notices:\n  bogus: 1\n"                    => "notices.bogus unknown key",
        "notices: true\n"                           => "notices must be a mapping",
        "notices: null\n"                           => "notices must be a mapping",
        "notices:\n  enabled: \"true\"\n"           => "notices.enabled must be a boolean",
        "notices:\n  health_window_ms: \"10\"\n"    => "notices.health_window_ms must be an integer",
        "notices:\n  health_window_ms: 10.0\n"      => "notices.health_window_ms must be an integer",
        "notices:\n  health_window_ms: 999\n"       => "notices.health_window_ms must be in 1000..300000",
        "notices:\n  health_window_ms: 300001\n"    => "notices.health_window_ms must be in 1000..300000",
        "notices:\n  source_cooldown_ms: false\n"   => "notices.source_cooldown_ms must be an integer",
        "notices:\n  source_cooldown_ms: -1\n"      => "notices.source_cooldown_ms must be in 0..3600000",
        "notices:\n  source_cooldown_ms: 3600001\n" => "notices.source_cooldown_ms must be in 0..3600000",
        "notices:\n  max_targets: 0\n"              => "notices.max_targets must be in 1..1000",
        "notices:\n  max_targets: 1001\n"           => "notices.max_targets must be in 1..1000",
        "notices:\n  max_body_bytes: 255\n"         => "notices.max_body_bytes must be in 256..16384",
        "notices:\n  max_body_bytes: 16385\n"       => "notices.max_body_bytes must be in 256..16384",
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
        notices:
          health_window_ms: 999
          source_cooldown_ms: 3600001
          max_targets: 0
          max_body_bytes: 16385
        agents:
          main:
            model: fake/chat
        YAML
      errors = Platform::Config::Loader.validate(config)
      joined = errors.join("\n")
      joined.should contain("notices.health_window_ms must be in 1000..300000")
      joined.should contain("notices.source_cooldown_ms must be in 0..3600000")
      joined.should contain("notices.max_targets must be in 1..1000")
      joined.should contain("notices.max_body_bytes must be in 256..16384")
    end

    it "热更新成功替换 notices 快照，非法候选整体拒绝并保留旧配置" do
      dir = notices_cfg_reload_dir("reload")
      path = dir / "config.yaml"
      base = <<-YAML
        agents:
          main: { model: fake/chat }
        notices:
          enabled: true
          health_window_ms: 30000
          source_cooldown_ms: 60000
          max_targets: 100
          max_body_bytes: 4096
        YAML
      File.write(path, base)
      applied = [] of Int32
      manager = Platform::Config::ReloadManager.new(path.to_s) do |config|
        applied << config.notices.max_body_bytes
        Platform::Config::ApplyOutcome.new([] of String, [] of String)
      end
      manager.reload_from_file.accepted.should be_true
      current = Platform::Config::CURRENT.get.notices
      current.enabled?.should be_true
      current.max_body_bytes.should eq(4096)

      updated = base.sub("max_body_bytes: 4096", "max_body_bytes: 1024")
        .sub("enabled: true", "enabled: false")
      manager.reload_from_content(updated).accepted.should be_true
      refreshed = Platform::Config::CURRENT.get.notices
      refreshed.enabled?.should be_false
      refreshed.max_body_bytes.should eq(1024)
      applied.last.should eq(1024)

      bad_range = base.sub("max_body_bytes: 4096", "max_body_bytes: 255")
      rejected = manager.reload_from_content(bad_range)
      rejected.accepted.should be_false
      rejected.errors.join("\n").should contain("notices.max_body_bytes must be in 256..16384")
      old = Platform::Config::CURRENT.get.notices
      old.enabled?.should be_false
      old.max_body_bytes.should eq(1024)

      bad_key = base.sub("max_targets: 100", "mystery: 1")
      rejected_key = manager.reload_from_content(bad_key)
      rejected_key.accepted.should be_false
      rejected_key.errors.join("\n").should contain("notices.mystery unknown key")
      Platform::Config::CURRENT.get.notices.max_body_bytes.should eq(1024)
    ensure
      FileUtils.rm_rf(dir) if dir
    end
  end
end
