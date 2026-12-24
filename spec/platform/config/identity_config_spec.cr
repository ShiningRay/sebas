# spec-external-ok: 配置装载与校验用例，仅在临时目录读写本地配置
require "spec"
require "file_utils"
require "random/secure"
require "../../../src/platform/config/loader"
require "../../../src/platform/config/reload"
require "../../../src/platform/config/agent_manifest_parser"
require "../../../src/agents/identity_prompt"
require "../../../src/agents/memory/settings"

module Sebas
  describe "身份块配置链（M11.8-WP1 #1215，契约 agent-identity-prompt.md §5）" do
    it "E3 默认值与逐字段继承：内置默认 → 顶层 identity.inject → agents.<id>.identity.inject" do
      legacy = <<-YAML
        agents:
          main:
            model: fake/chat
        YAML
      config = Platform::Config::Loader.from_content(legacy)
      config.identity.should be_nil
      config.agents["main"].identity.should be_nil
      default = Agents::Identity::Settings.resolve(config, "main")
      default.inject.enabled.should be_true
      default.inject.time.should eq("date")

      yaml = <<-YAML
        identity:
          inject: { enabled: false, time: timestamp }
        agents:
          main:
            model: fake/chat
          writer:
            model: fake/chat
            identity:
              inject: { enabled: true }
          quiet:
            model: fake/chat
            identity:
              inject: { enabled: false, time: off }
        YAML
      config2 = Platform::Config::Loader.from_content(yaml)
      inherited = Agents::Identity::Settings.resolve(config2, "main")
      inherited.inject.enabled.should be_false
      inherited.inject.time.should eq("timestamp")

      overridden = Agents::Identity::Settings.resolve(config2, "writer")
      overridden.inject.enabled.should be_true
      overridden.inject.time.should eq("timestamp")

      quiet = Agents::Identity::Settings.resolve(config2, "quiet")
      quiet.inject.enabled.should be_false
      quiet.inject.time.should eq("off")

      ghost = Agents::Identity::Settings.resolve(config2, "ghost")
      ghost.inject.enabled.should be_false
      ghost.inject.time.should eq("timestamp")

      # 与 memory.inject.enabled 完全解耦
      decoupled = Platform::Config::Loader.from_content(<<-YAML)
        gateway:
          memory:
            inject: { enabled: false }
        identity:
          inject: { enabled: true }
        agents:
          main:
            model: fake/chat
            memory:
              inject: { enabled: false }
        YAML
      Agents::Identity::Settings.resolve(decoupled, "main").inject.enabled.should be_true
      Agents::Memory::Settings.resolve(decoupled, "main").inject.enabled.should be_false
    end

    it "E3 非法值装载期拒绝：未知键 / 非布尔 / 非法 time / 非 mapping" do
      cases = {
        "unknown top key" => {
          <<-YAML,
            identity:
              bogus: 1
            agents:
              main:
                model: fake/chat
            YAML
          "identity.bogus unknown key",
        },
        "unknown inject key" => {
          <<-YAML,
            identity:
              inject:
                enabled: true
                mystery: 1
            agents:
              main:
                model: fake/chat
            YAML
          "identity.inject.mystery unknown key",
        },
        "non-bool enabled" => {
          <<-YAML,
            identity:
              inject: { enabled: "false" }
            agents:
              main:
                model: fake/chat
            YAML
          "identity.inject.enabled must be a boolean",
        },
        "invalid time" => {
          <<-YAML,
            identity:
              inject: { time: weekly }
            agents:
              main:
                model: fake/chat
            YAML
          "identity.inject.time must be date, timestamp, or off",
        },
        "non-mapping identity" => {
          <<-YAML,
            identity: true
            agents:
              main:
                model: fake/chat
            YAML
          "identity must be a mapping",
        },
        "non-mapping inject" => {
          <<-YAML,
            identity:
              inject: true
            agents:
              main:
                model: fake/chat
            YAML
          "identity.inject must be a mapping",
        },
        "agent unknown key" => {
          <<-YAML,
            agents:
              main:
                model: fake/chat
                identity:
                  inject: { enabled: false, extra: 1 }
            YAML
          "agents.main.identity.inject.extra unknown key",
        },
        "agent invalid time" => {
          <<-YAML,
            agents:
              main:
                model: fake/chat
                identity:
                  inject: { time: sometimes }
            YAML
          "agents.main.identity.inject.time must be date, timestamp, or off",
        },
      }
      cases.each do |_label, (yaml, expected)|
        err = expect_raises(Platform::Config::ValidationError) do
          Platform::Config::Loader.from_content(yaml)
        end
        err.errors.join("\n").should contain(expected)
      end

      # YAML 1.1 未加引号的 off 解析为 Bool false：按 off 接受并归一。
      off_config = Platform::Config::Loader.from_content(<<-YAML)
        identity:
          inject: { time: off }
        agents:
          main:
            model: fake/chat
        YAML
      off_config.identity.as(Platform::Config::IdentityConfig)
        .inject.as(Platform::Config::IdentityInjectConfig).time.should eq("off")
      Agents::Identity::Settings.resolve(off_config, "main").inject.time.should eq("off")
    end

    it "E3 热更新失败原子性：非法 identity 拒绝并保留旧配置" do
      dir = Path[Dir.tempdir, "sebas-identity-config-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      previous = Platform::Config::CURRENT.get
      begin
        path = dir / "config.yaml"
        base = <<-YAML
          identity:
            inject: { enabled: true, time: date }
          agents:
            main:
              model: fake/chat
          YAML
        File.write(path, base)
        manager = Platform::Config::ReloadManager.new(path.to_s) do |_config|
          Platform::Config::ApplyOutcome.new([] of String, [] of String)
        end
        manager.reload_from_file.accepted.should be_true
        Agents::Identity::Settings.resolve(Platform::Config::CURRENT.get, "main").inject.time.should eq("date")

        updated = base.gsub("time: date", "time: timestamp")
        manager.reload_from_content(updated).accepted.should be_true
        Agents::Identity::Settings.resolve(Platform::Config::CURRENT.get, "main").inject.time.should eq("timestamp")

        invalid = updated.gsub("time: timestamp", "time: weekly")
        rejected = manager.reload_from_content(invalid)
        rejected.accepted.should be_false
        rejected.errors.join("\n").should contain("identity.inject.time")
        Agents::Identity::Settings.resolve(Platform::Config::CURRENT.get, "main").inject.time.should eq("timestamp")

        invalid_key = updated.gsub("enabled: true", "enabled: true, bogus: 1")
        rejected2 = manager.reload_from_content(invalid_key)
        rejected2.accepted.should be_false
        rejected2.errors.join("\n").should contain("identity.inject.bogus")
        Agents::Identity::Settings.resolve(Platform::Config::CURRENT.get, "main").inject.enabled.should be_true
      ensure
        Platform::Config::CURRENT.set(previous)
        FileUtils.rm_rf(dir)
      end
    end

    it "AMF identity 映射接受 inject 并拒绝未知字段与非法枚举" do
      manifest = Platform::Config::AgentManifestParser.parse(<<-YAML, source: "agents.d/writer.yml")
        amf: v1
        id: writer
        model: fake/chat
        identity:
          inject: { enabled: false, time: timestamp }
        YAML
      config = manifest.config
      config.should_not be_nil
      identity = config.as(Platform::Config::AgentConfig).identity
      identity.should_not be_nil
      inject = identity.as(Platform::Config::IdentityConfig).inject
      inject.should_not be_nil
      inject.as(Platform::Config::IdentityInjectConfig).enabled.should be_false
      inject.as(Platform::Config::IdentityInjectConfig).time.should eq("timestamp")

      error = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse(<<-YAML, source: "agents.d/broken.yml")
          amf: v1
          id: broken
          model: fake/chat
          identity:
            inject: { enabled: "no", time: weekly, mystery: 1 }
          YAML
      end
      message = error.message.as(String)
      message.should contain("#broken.identity.inject.enabled: must be a boolean")
      message.should contain("#broken.identity.inject.time: must be date, timestamp, or off")
      message.should contain("#broken.identity.inject.mystery: unknown field")
    end
  end
end
