require "spec"
require "file_utils"
require "../../../src/platform/config/reload"
require "../../../src/platform/config/loader"

private def solo_loader_tmp(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-solo-loader", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def solo_write_agents_d(dir : Path, file : String, id : String) : Nil
  FileUtils.mkdir_p(dir / "agents.d")
  File.write(dir / "agents.d" / file, "amf: v1\nid: #{id}\nmodel: fake/#{id}\n")
end

module Sebas
  describe "solo mode config contract" do
    it "defaults mode to multi and rejects unknown mode values" do
      default_config = Platform::Config::Loader.from_content("agents:\n  main: { model: fake/chat }\n")
      default_config.mode.should eq("multi")
      default_config.solo?.should be_false
      default_config.solo_agent_id.should be_nil
      default_config.default_agent_id.should eq("main")

      ex = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content("mode: single\nagents:\n  main: { model: fake/chat }\n")
      end
      ex.message.to_s.should contain("mode must be multi or solo")
    end

    it "synthesizes main for empty agents in solo and keeps a single custom agent id" do
      generated = Platform::Config::Loader.from_content(<<-YAML)
        mode: solo
        providers:
          deepseek:
            api_key: sk-test
        YAML
      generated.solo?.should be_true
      generated.agents.keys.should eq(["main"])
      generated.solo_agent_id.should eq("main")
      generated.default_agent_id.should eq("main")
      generated.bindings.should be_empty

      custom = Platform::Config::Loader.from_content(<<-YAML)
        mode: solo
        agents:
          assistant:
            model: fake/custom
        YAML
      custom.agents.keys.should eq(["assistant"])
      custom.solo_agent_id.should eq("assistant")
      custom.default_agent_id.should eq("assistant")
    end

    it "rejects multiple agents after agents.d merge and applies agents.d before default main" do
      dir = solo_loader_tmp("agents-d")
      solo_write_agents_d(dir, "helper.yml", "helper")

      one_from_d = Platform::Config::Loader.from_content("mode: solo\nagents: {}\n", dir)
      one_from_d.agents.keys.should eq(["helper"])
      one_from_d.solo_agent_id.should eq("helper")

      solo_write_agents_d(dir, "second.yml", "second")
      ex = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content("mode: solo\nagents: {}\n", dir)
      end
      ex.message.to_s.should contain("mode: solo requires exactly one agent")

      ex2 = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(<<-YAML, dir)
          mode: solo
          agents:
            helper: { model: fake/chat }
            extra: { model: fake/extra }
          YAML
      end
      ex2.message.to_s.should contain("configured 3")
    end

    it "locks explicit bindings to the solo agent and relaxes group exclusivity only in solo" do
      solo = Platform::Config::Loader.from_content(<<-YAML)
        mode: solo
        agents:
          assistant: { model: fake/chat }
        bindings:
          - { channel: lark, peer: oc_group_a, agent: assistant }
          - { channel: lark, peer: oc_group_b, agent: assistant }
          - { channel: telegram, peer: "123", agent: assistant }
        YAML
      solo.bindings.size.should eq(3)

      ex = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(<<-YAML)
          mode: solo
          agents:
            assistant: { model: fake/chat }
          bindings:
            - { channel: email, agent: other }
          YAML
      end
      ex.message.to_s.should contain("must target solo agent 'assistant' in solo mode")

      # 非 solo 的群绑定独占规则不变
      multi_ex = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(<<-YAML)
          agents:
            main: { model: fake/chat }
          bindings:
            - { channel: lark, peer: oc_group_a, agent: main }
            - { channel: telegram, peer: "123", agent: main }
          YAML
      end
      multi_ex.message.to_s.should contain("a group explicit binding must be the agent's only binding")
    end

    it "rejects hot reload into multi-agent solo or conflicting binding and keeps previous config" do
      dir = solo_loader_tmp("reload")
      path = dir / "config.yaml"
      initial_raw = "mode: solo\nagents:\n  assistant: { model: fake/a }\n"
      File.write(path, initial_raw)
      previous = Platform::Config::CURRENT.get
      begin
        applied = [] of String
        manager = Platform::Config::ReloadManager.new(path.to_s) do |cfg|
          applied << (cfg.solo_agent_id || "multi")
          Platform::Config::ApplyOutcome.new([] of String, [] of String)
        end

        r1 = manager.reload_from_content(initial_raw)
        r1.accepted.should be_true
        Platform::Config::CURRENT.get.solo_agent_id.should eq("assistant")

        r2 = manager.reload_from_content(<<-YAML)
          mode: solo
          agents:
            assistant: { model: fake/a }
            extra: { model: fake/b }
          YAML
        r2.accepted.should be_false
        r2.errors.join("\n").should contain("requires exactly one agent")
        Platform::Config::CURRENT.get.solo_agent_id.should eq("assistant")

        r3 = manager.reload_from_content(<<-YAML)
          mode: solo
          agents:
            writer: { model: fake/w }
          bindings:
            - { channel: email, agent: assistant }
          YAML
        r3.accepted.should be_false
        Platform::Config::CURRENT.get.solo_agent_id.should eq("assistant")

        r4 = manager.reload_from_content("mode: solo\nagents:\n  writer: { model: fake/w }\n")
        r4.accepted.should be_true
        Platform::Config::CURRENT.get.solo_agent_id.should eq("writer")

        r5 = manager.reload_from_content(<<-YAML)
          mode: multi
          agents:
            writer: { model: fake/w }
            helper: { model: fake/h }
          YAML
        r5.accepted.should be_true
        Platform::Config::CURRENT.get.solo?.should be_false
        applied.should eq(["assistant", "writer", "multi"])
      ensure
        Platform::Config::CURRENT.set(previous)
      end
    end
  end
end
