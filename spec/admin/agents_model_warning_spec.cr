require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

# agents.create / update 的模型软校验（M9.5-WP3 #728 · 契约 models-admin.md §6）：
# 写成功后只读缓存；缓存命中且 model 不在清单中 → 回执加 warnings；未命中/不可
# 解析不警告、不拉取、不阻断写入。
module Sebas
  module AgentsModelWarningSpecSupport
    CONFIG_YAML = <<-YAML
      agents:
        main:
          model: "main/model"
        tpl:
          model: "tpl/model"
      YAML

    class Fixture
      getter root : Path
      getter store : Platform::Store::Store
      getter registry : Agents::AgentRegistry
      getter config_path : Path
      getter admin : Agents::AgentAdmin
      getter commands : Admin::Service::Commands

      def initialize
        @root = Path[Dir.tempdir, "sebas-model-warning-spec", Random::Secure.hex(6)]
        FileUtils.mkdir_p(@root)
        @store = Platform::Store::Store.new(@root / "sebas.db")
        @registry = Agents::AgentRegistry.new(@root / "agents")
        write_template("main", "main soul\n")
        write_template("tpl", "template soul\n")
        @config_path = @root / "config.yaml"
        File.write(@config_path, CONFIG_YAML)
        @admin = Agents::AgentAdmin.new(@registry, @store, @config_path) { reload_config }
        load_and_publish
        @commands = Admin::Service::Commands.new(@store, @root)
        @commands.agent_admin = @admin
      end

      def close : Nil
        @store.close
      end

      private def reload_config : Hash(String, JSON::Any)
        load_and_publish
        {"accepted" => JSON::Any.new(true), "errors" => JSON::Any.new([] of JSON::Any)} of String => JSON::Any
      end

      def load_and_publish : Platform::Config::Config
        config = Platform::Config::Loader.from_content(File.read(@config_path), @config_path.parent)
        Platform::Config::CURRENT.set(config)
        config
      end

      def write_template(name : String, content : String) : Nil
        dir = @root / "agents" / name
        FileUtils.mkdir_p(dir)
        File.write(dir / "SOUL.md", content)
        File.write(dir / "persona.yaml", "name: #{name}\n")
      end

      def create(agent_id : String) : Admin::Service::Result
        @commands.call("agents.create", {
          "agent_id" => JSON::Any.new(agent_id),
          "template" => JSON::Any.new("tpl"),
        }) || raise "agents.create 未返回结果"
      end

      def update(agent_id : String, model : String) : Admin::Service::Result
        @commands.call("agents.update", {
          "agent_id" => JSON::Any.new(agent_id),
          "patch"    => JSON::Any.new({"model" => JSON::Any.new(model)}),
        }) || raise "agents.update 未返回结果"
      end

      def warnings(result : Admin::Service::Result) : Array(String)
        payload = result.payload
        return [] of String unless payload
        list = payload["warnings"]?.try(&.as_a?)
        return [] of String unless list
        list.compact_map(&.as_s?)
      end
    end
  end

  describe Admin::Service::Commands do
    it "create：缓存命中且 model 不在清单 → 回执带 warning，配置照常写入" do
      fixture = AgentsModelWarningSpecSupport::Fixture.new
      begin
        fixture.commands.model_catalog = ->(provider : String) do
          provider == "tpl" ? ["tpl/other"] : nil
        end
        result = fixture.create("worker")
        result.status.should eq(200)
        fixture.warnings(result).should eq(["model 'tpl/model' not found in tpl model list"])
        fixture.load_and_publish
        Platform::Config::CURRENT.get.agents["worker"]?.should_not be_nil
      ensure
        fixture.close
      end
    end

    it "create：缓存命中且 model 在清单 → 无 warning" do
      fixture = AgentsModelWarningSpecSupport::Fixture.new
      begin
        fixture.commands.model_catalog = ->(provider : String) do
          provider == "tpl" ? ["tpl/model"] : nil
        end
        result = fixture.create("worker")
        result.status.should eq(200)
        fixture.warnings(result).should be_empty
      ensure
        fixture.close
      end
    end

    it "create：缓存未命中（catalog 回 nil）→ 不警告、不拉取、不阻断" do
      fixture = AgentsModelWarningSpecSupport::Fixture.new
      begin
        calls = 0
        fixture.commands.model_catalog = ->(_provider : String) do
          calls += 1
          nil.as(Array(String)?)
        end
        result = fixture.create("worker")
        result.status.should eq(200)
        calls.should eq(1)
        fixture.warnings(result).should be_empty
      ensure
        fixture.close
      end
    end

    it "未注入 catalog → 回执不含 warnings" do
      fixture = AgentsModelWarningSpecSupport::Fixture.new
      begin
        result = fixture.create("worker")
        result.status.should eq(200)
        result.payload.try(&.["warnings"]?).should be_nil
      ensure
        fixture.close
      end
    end

    it "update：改成清单外的 model → warning，配置照常写入" do
      fixture = AgentsModelWarningSpecSupport::Fixture.new
      begin
        fixture.create("worker")
        fixture.commands.model_catalog = ->(provider : String) do
          provider == "tpl" ? ["tpl/model"] : nil
        end
        result = fixture.update("worker", "tpl/ghost")
        result.status.should eq(200)
        fixture.warnings(result).should eq(["model 'tpl/ghost' not found in tpl model list"])
        fixture.load_and_publish
        Platform::Config::CURRENT.get.agents["worker"].model.should eq("tpl/ghost")
      ensure
        fixture.close
      end
    end
  end
end
