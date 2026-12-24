# spec-external-ok: 配置装载与校验用例，仅在临时目录读写本地配置
require "spec"
require "file_utils"
require "random/secure"
require "../../../src/platform/config/loader"
require "../../../src/platform/config/reload"
require "../../../src/platform/config/agent_manifest_parser"
require "../../../src/agents/memory/settings"

module Sebas
  describe "记忆配置链（M11.3-WP1 #956，契约 §4.7 / E18）" do
    it "E18 未配置 memory.* 的存量配置装载行为不变" do
      legacy = <<-YAML
        agents:
          main:
            model: fake/chat
        YAML
      config = Platform::Config::Loader.from_content(legacy)
      config.gateway.memory.should be_nil
      config.agents["main"].memory.should be_nil
      (config.agents["main"].memory.try(&.window) || 50).should eq(50)

      resolved = ::Sebas::Agents::Memory::Settings.resolve(config, "main")
      resolved.inject.enabled.should be_true
      resolved.inject.soul.should eq(4000)
      resolved.inject.memory.should eq(2000)
      resolved.inject.user.should eq(1000)
      resolved.consolidate.enabled.should be_true
      resolved.consolidate.window.should eq(50)
      resolved.consolidate.idle_after.should eq(30.minutes)
      resolved.history.max_lines.should eq(2000)
      resolved.history.entry_chars.should eq(200)

      explicit_window = <<-YAML
        agents:
          main:
            model: fake/chat
            memory: { window: 50 }
        YAML
      config2 = Platform::Config::Loader.from_content(explicit_window)
      config2.agents["main"].memory.try(&.window).should eq(50)
      config2.agents["main"].memory.try(&.inject).should be_nil
      config2.agents["main"].memory.try(&.consolidate).should be_nil
      config2.agents["main"].memory.try(&.history).should be_nil
    end

    it "继承链：内置默认 → gateway.memory → agents.<id>.memory，逐字段回退且保留 false" do
      yaml = <<-YAML
        gateway:
          memory:
            inject: { enabled: false, soul: 100, memory: 0, user: 50 }
            consolidate: { enabled: false, window: 10, idle_after: 2h }
            history: { max_lines: 5, entry_chars: 20 }
        agents:
          main:
            model: fake/chat
          writer:
            model: fake/chat
            memory:
              window: 12
              inject: { enabled: true, soul: 300 }
              consolidate: { window: 7 }
              history: { max_lines: 9 }
        YAML
      config = Platform::Config::Loader.from_content(yaml)

      inherited = ::Sebas::Agents::Memory::Settings.resolve(config, "main")
      inherited.inject.enabled.should be_false
      inherited.inject.soul.should eq(100)
      inherited.inject.memory.should eq(0)
      inherited.inject.user.should eq(50)
      inherited.consolidate.enabled.should be_false
      inherited.consolidate.window.should eq(10)
      inherited.consolidate.idle_after.should eq(2.hours)
      inherited.history.max_lines.should eq(5)
      inherited.history.entry_chars.should eq(20)

      overridden = ::Sebas::Agents::Memory::Settings.resolve(config, "writer")
      overridden.inject.enabled.should be_true
      overridden.inject.soul.should eq(300)
      overridden.inject.memory.should eq(0)
      overridden.inject.user.should eq(50)
      overridden.consolidate.enabled.should be_false
      overridden.consolidate.window.should eq(7)
      overridden.consolidate.idle_after.should eq(2.hours)
      overridden.history.max_lines.should eq(9)
      overridden.history.entry_chars.should eq(20)
      config.agents["writer"].memory.try(&.window).should eq(12)

      unknown = ::Sebas::Agents::Memory::Settings.resolve(config, "ghost")
      unknown.inject.enabled.should be_false
      unknown.consolidate.window.should eq(10)
      unknown.history.max_lines.should eq(5)
    end

    it "非法值装载期拒绝：负数预算 / 非正阈值 / 未知时长串" do
      bad_inject = <<-YAML
        gateway:
          memory:
            inject: { soul: -1, memory: -2, user: -3 }
        agents:
          main:
            model: fake/chat
            memory:
              inject: { soul: -4 }
        YAML
      err = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(bad_inject)
      end
      message = err.errors.join("\n")
      message.should contain("gateway.memory.inject.soul")
      message.should contain("gateway.memory.inject.memory")
      message.should contain("gateway.memory.inject.user")
      message.should contain("agents.main.memory.inject.soul")

      bad_consolidate = <<-YAML
        agents:
          main:
            model: fake/chat
            memory:
              consolidate: { window: 0, idle_after: soon }
        YAML
      err2 = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(bad_consolidate)
      end
      err2.errors.join("\n").should contain("agents.main.memory.consolidate.window")
      err2.errors.join("\n").should contain("agents.main.memory.consolidate.idle_after")

      bad_history = <<-YAML
        gateway:
          memory:
            consolidate: { idle_after: 0m }
            history: { max_lines: 0, entry_chars: -5 }
        agents:
          main:
            model: fake/chat
        YAML
      err3 = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(bad_history)
      end
      err3.errors.join("\n").should contain("gateway.memory.consolidate.idle_after")
      err3.errors.join("\n").should contain("gateway.memory.history.max_lines")
      err3.errors.join("\n").should contain("gateway.memory.history.entry_chars")

      valid = <<-YAML
        gateway:
          memory:
            inject: { enabled: false, soul: 0, memory: 0, user: 0 }
            consolidate: { enabled: false, window: 1, idle_after: 90s }
            history: { max_lines: 1, entry_chars: 1 }
        agents:
          main:
            model: fake/chat
        YAML
      loaded = Platform::Config::Loader.from_content(valid)
      resolved = ::Sebas::Agents::Memory::Settings.resolve(loaded, "main")
      resolved.inject.enabled.should be_false
      resolved.inject.soul.should eq(0)
      resolved.consolidate.idle_after.should eq(90.seconds)
      resolved.history.max_lines.should eq(1)
    end

    it "热更新：合法 memory.* 生效，非法值拒绝并保旧" do
      dir = Path[Dir.tempdir, "sebas-memory-config-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      begin
        path = dir / "config.yaml"
        base = <<-YAML
          agents:
            main:
              model: fake/chat
          YAML
        File.write(path, base)
        manager = Platform::Config::ReloadManager.new(path.to_s) do |_config|
          Platform::Config::ApplyOutcome.new([] of String, [] of String)
        end
        manager.reload_from_file.accepted.should be_true

        updated = <<-YAML
          gateway:
            memory:
              inject: { soul: 800 }
              history: { max_lines: 25 }
          agents:
            main:
              model: fake/chat
          YAML
        result = manager.reload_from_content(updated)
        result.accepted.should be_true
        current = Platform::Config::CURRENT.get
        ::Sebas::Agents::Memory::Settings.resolve(current, "main").inject.soul.should eq(800)
        ::Sebas::Agents::Memory::Settings.resolve(current, "main").history.max_lines.should eq(25)

        invalid = updated.gsub("soul: 800", "soul: -1")
        rejected = manager.reload_from_content(invalid)
        rejected.accepted.should be_false
        rejected.errors.join("\n").should contain("gateway.memory.inject.soul")
        kept = Platform::Config::CURRENT.get
        ::Sebas::Agents::Memory::Settings.resolve(kept, "main").inject.soul.should eq(800)
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "AMF memory 映射接受 inject / consolidate / history 并拒绝未知字段" do
      manifest = Platform::Config::AgentManifestParser.parse(<<-YAML, source: "agents.d/writer.yml")
        amf: v1
        id: writer
        model: fake/chat
        memory:
          window: 12
          inject: { enabled: false, soul: 0, memory: 500, user: 100 }
          consolidate: { enabled: true, window: 8, idle_after: 15m }
          history: { max_lines: 40, entry_chars: 80 }
        YAML
      memory = manifest.config.as(Platform::Config::AgentConfig).memory
        .as(Platform::Config::MemoryConfig)
      memory.window.should eq(12)
      memory.inject.as(Platform::Config::MemoryInjectConfig).soul.should eq(0)
      memory.inject.as(Platform::Config::MemoryInjectConfig).enabled.should be_false
      memory.consolidate.as(Platform::Config::MemoryConsolidateConfig).idle_after.should eq("15m")
      memory.history.as(Platform::Config::MemoryHistoryConfig).max_lines.should eq(40)

      error = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse(<<-YAML, source: "agents.d/broken.yml")
          amf: v1
          id: broken
          model: fake/chat
          memory:
            inject: { mystery: 1 }
            consolidate: { window: "ten" }
            history: { max_lines: "many" }
          YAML
      end
      message = error.message.as(String)
      message.should contain("#broken.memory.inject.mystery: unknown field")
      message.should contain("#broken.memory.consolidate.window: must be a 32-bit integer")
      message.should contain("#broken.memory.history.max_lines: must be a 32-bit integer")
    end
  end
end
