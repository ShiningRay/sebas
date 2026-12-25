require "spec"
require "file_utils"
require "../../src/platform/config/loader"
require "../../src/platform/store/store"
require "../../src/agents/agents"
require "../../src/agents/agent_admin"

module Sebas
  private class SoloAgentAdminHarness
    getter root : Path
    getter store : Platform::Store::Store
    getter registry : Agents::AgentRegistry
    getter config_path : Path
    getter admin : Agents::AgentAdmin

    def initialize
      @root = Path[Dir.tempdir, "sebas-solo-agent-admin", Random::Secure.hex(6)]
      FileUtils.mkdir_p(@root)
      @store = Platform::Store::Store.new(@root / "sebas.db")
      @registry = Agents::AgentRegistry.new(@root / "agents")
      FileUtils.mkdir_p(@registry.root / "assistant")
      File.write(@registry.root / "assistant" / "SOUL.md", "assistant soul\n")
      @config_path = @root / "config.yaml"
      File.write(@config_path, initial_yaml)
      Platform::Config::CURRENT.set(Platform::Config::Loader.load(@config_path, config_dir: @config_path.parent))
      @admin = Agents::AgentAdmin.new(@registry, @store, @config_path) { reload_config }
    end

    def initial_yaml : String
      <<-YAML
        mode: solo
        agents:
          assistant:
            model: test/model
        YAML
    end

    def raw : String
      File.read(@config_path)
    end

    def close : Nil
      @store.close
      FileUtils.rm_rf(@root)
    end

    private def reload_config : Hash(String, JSON::Any)
      config = Platform::Config::Loader.load(@config_path, config_dir: @config_path.parent)
      Platform::Config::CURRENT.set(config)
      {
        "accepted" => JSON::Any.new(true),
        "errors"   => JSON::Any.new([] of JSON::Any),
      } of String => JSON::Any
    rescue ex : Platform::Config::ConfigError
      {
        "accepted" => JSON::Any.new(false),
        "errors"   => JSON::Any.new([JSON::Any.new(ex.message.to_s)]),
      } of String => JSON::Any
    end
  end

  describe "AgentAdmin under solo mode" do
    it "rejects create and import of a second agent with full rollback, while allowing update of the sole agent" do
      previous = Platform::Config::CURRENT.get
      harness = SoloAgentAdminHarness.new
      begin
        baseline = harness.raw
        expect_raises(Agents::AgentAdminError, /requires exactly one agent/) do
          harness.admin.create("", "second", model: "test/second")
        end
        harness.raw.should eq(baseline)
        Dir.exists?(harness.registry.root / "second").should be_false
        Platform::Config::CURRENT.get.agents.keys.should eq(["assistant"])

        import_dir = harness.root / "import-src"
        Dir.mkdir_p(import_dir)
        File.write(import_dir / "imported.yml", "amf: v1\nid: imported\nmodel: fake/imported\n")
        expect_raises(Agents::AgentAdminError, /requires exactly one agent/) do
          harness.admin.import_path(import_dir.to_s)
        end
        harness.raw.should eq(baseline)
        Dir.exists?(harness.registry.root / "imported").should be_false
        agents_d = harness.config_path.parent / "agents.d"
        if Dir.exists?(agents_d)
          Dir.children(agents_d).should be_empty
        end
        Platform::Config::Loader.load(harness.config_path, config_dir: harness.config_path.parent)

        # 严格单 Agent 不阻碍修改这一个 agent 自身
        updated = harness.admin.update("assistant", {"display_name" => JSON::Any.new("Solo Assistant")})
        updated["changed"].as_a.map(&.as_s).should contain("display_name")
        loaded = Platform::Config::Loader.load(harness.config_path, config_dir: harness.config_path.parent)
        loaded.agents["assistant"].display_name.should eq("Solo Assistant")
        loaded.agents.size.should eq(1)
      ensure
        harness.close
        Platform::Config::CURRENT.set(previous)
      end
    end
  end
end
