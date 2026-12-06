require "spec"
require "file_utils"
require "../../src/platform/config/loader"
require "../../src/platform/config/schema"
require "../../src/platform/store/store"
require "../../src/agents/agents"
require "../../src/agents/agent_admin"

# agent 管理面写路径（M7.3-WP1 #429 · 契约 tui-agent-view.md §4.3）：
# agents.create / agents.update 的校验、原子发布、reload 回滚与账本。
# 用临时 agents 根 + 临时 config.yaml；reload 走真实 Config::Loader 校验，
# :reject 模式模拟「配置被拒 → 旧配置仍生效」的回滚路径。
module Sebas
  module AgentAdminSpecSupport
    CONFIG_YAML = <<-YAML
      agents:
        main:
          model: "test/model"
        tpl:
          model: "tpl/model"
          display_name: "Template"
          tags:
            - seed
      YAML

    class Fixture
      getter root : Path
      getter store : Platform::Store::Store
      getter registry : Agents::AgentRegistry
      getter config_path : Path
      getter admin : Agents::AgentAdmin
      getter reloads : Int32 = 0
      property reload_mode : Symbol

      def initialize(@reload_mode : Symbol = :accept)
        @root = Path[Dir.tempdir, "sebas-agent-admin-spec", Random::Secure.hex(6)]
        FileUtils.mkdir_p(@root)
        @store = Platform::Store::Store.new(@root / "sebas.db")
        @registry = Agents::AgentRegistry.new(@root / "agents")
        write_template("main", "main soul\n")
        write_template("tpl", "template soul\n")
        @config_path = @root / "config.yaml"
        File.write(@config_path, CONFIG_YAML)
        @admin = Agents::AgentAdmin.new(@registry, @store, @config_path) { reload_config }
        load_and_publish
      end

      def close : Nil
        @store.close
      end

      def load_and_publish : Platform::Config::Config
        config = Platform::Config::Loader.from_content(File.read(@config_path), @config_path.parent)
        Platform::Config::CURRENT.set(config)
        config
      end

      def config : Platform::Config::Config
        Platform::Config::Loader.load(@config_path)
      end

      def raw : String
        File.read(@config_path)
      end

      def agent_root(id : String) : Path
        @registry.root / id
      end

      private def reload_config : Hash(String, JSON::Any)
        @reloads += 1
        if @reload_mode == :reject
          return {
            "accepted" => JSON::Any.new(false),
            "errors"   => JSON::Any.new([JSON::Any.new("config rejected by test")]),
          } of String => JSON::Any
        end
        load_and_publish
        {
          "accepted" => JSON::Any.new(true),
          "errors"   => JSON::Any.new([] of JSON::Any),
        } of String => JSON::Any
      end

      private def write_template(id : String, soul : String) : Nil
        dir = @registry.root / id
        FileUtils.mkdir_p(dir)
        File.write(dir / "SOUL.md", soul)
      end
    end

    def self.with_fixture(reload_mode : Symbol = :accept, &)
      previous = Platform::Config::CURRENT.get
      fixture = Fixture.new(reload_mode)
      begin
        yield fixture
      ensure
        fixture.close
        Platform::Config::CURRENT.set(previous)
      end
    end
  end

  alias AgentAdminFixture = AgentAdminSpecSupport::Fixture

  describe "agents.create（§4.3）" do
    it "从模板建目录 + 写配置 + reload 后热生效，并记 agent.created 账本" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        receipt = fixture.admin.create("tpl", "worker", display_name: "Worker", tags: ["ops"],
          persona_patch: "be terse")

        receipt["agent_id"].as_s.should eq("worker")
        receipt["template"].as_s.should eq("tpl")
        receipt["display_name"].as_s.should eq("Worker")
        receipt["created_at"]?.should_not be_nil

        # 目录从模板克隆，人格 patch 追加到 SOUL.md
        soul = fixture.agent_root("worker") / "SOUL.md"
        File.exists?(soul).should be_true
        File.read(soul).should contain("template soul")
        File.read(soul).should contain("be terse")

        # 配置只动 agents.worker，其他键原样保留
        config = fixture.config
        config.agents["worker"].model.should eq("tpl/model")
        config.agents["worker"].display_name.should eq("Worker")
        config.agents["worker"].tags.should eq(["ops"])
        config.agents["main"].model.should eq("test/model")
        config.agents["tpl"].display_name.should eq("Template")

        # reload 只发生一次，且热生效进 CURRENT
        fixture.reloads.should eq(1)
        Platform::Config::CURRENT.get.agents.has_key?("worker").should be_true

        rows = fixture.store.ledger_replay("agent-admin:worker")
        rows.size.should eq(1)
        rows[0].kind.should eq("agent.created")
        JSON.parse(rows[0].payload)["template"].as_s.should eq("tpl")
      end
    end

    it "缺省 model 继承模板的模型（agents.<id> 缺 model 过不了 Loader 校验）" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        fixture.admin.create("tpl", "no-model")
        fixture.config.agents["no-model"].model.should eq("tpl/model")
      end
    end

    it "重复 id 拒绝且不覆盖既有目录/配置（幂等冲突）" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        first = fixture.admin.create("tpl", "worker", display_name: "First")
        before = fixture.raw
        expect_raises(Agents::AgentAdminError, /already exists/) do
          fixture.admin.create("tpl", "worker", display_name: "Second")
        end
        fixture.raw.should eq(before)
        fixture.config.agents["worker"].display_name.should eq("First")
        fixture.reloads.should eq(1) # 冲突在写之前拦下，不触发二次 reload
        first["agent_id"].as_s.should eq("worker")
      end
    end

    it "配置里已有同名 agent 时也拒绝（目录缺失也不许覆盖配置）" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        expect_raises(Agents::AgentAdminError, /already exists/) do
          fixture.admin.create("tpl", "main")
        end
        fixture.raw.should eq(AgentAdminSpecSupport::CONFIG_YAML)
      end
    end

    it "模板不存在时报错且不落盘" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        expect_raises(Agents::AgentAdminError, /template agent not found/) do
          fixture.admin.create("ghost", "worker")
        end
        Dir.exists?(fixture.agent_root("worker")).should be_false
        fixture.raw.should eq(AgentAdminSpecSupport::CONFIG_YAML)
        fixture.reloads.should eq(0)
      end
    end

    it "reload 拒绝时回滚目录与配置文件（先验后换）" do
      AgentAdminSpecSupport.with_fixture(:reject) do |fixture|
        before = fixture.raw
        expect_raises(Agents::AgentAdminError, /config rejected by reload/) do
          fixture.admin.create("tpl", "worker", tags: ["ops"])
        end
        Dir.exists?(fixture.agent_root("worker")).should be_false
        Dir.glob(fixture.registry.root / ".staging-*").should be_empty
        fixture.raw.should eq(before)
        Platform::Config::CURRENT.get.agents.has_key?("worker").should be_false
        fixture.store.ledger_replay("agent-admin:worker").should be_empty
      end
    end

    it "非法 agent_id 拒绝（路径穿越 / 大写 / 空）" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        ["../evil", "Worker", "", "a b"].each do |bad|
          expect_raises(Agents::AgentAdminError, /invalid agent_id/) do
            fixture.admin.create("tpl", bad)
          end
        end
        fixture.reloads.should eq(0)
      end
    end

    it "非法 tags 拒绝（格式 / 重复）" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        expect_raises(Agents::AgentAdminError, /invalid tag/) do
          fixture.admin.create("tpl", "worker", tags: ["Bad Tag"])
        end
        expect_raises(Agents::AgentAdminError, /duplicate tags/) do
          fixture.admin.create("tpl", "worker", tags: ["ops", "ops"])
        end
      end
    end
  end

  describe "agents.update（§4.3）" do
    it "只改补丁里显式出现的字段，其他字段与其他 agent 保持原样" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        receipt = fixture.admin.update("tpl", {"model" => JSON::Any.new("next/model")})
        receipt["changed"].as_a.map(&.as_s).should eq(["model"])

        config = fixture.config
        config.agents["tpl"].model.should eq("next/model")
        config.agents["tpl"].display_name.should eq("Template")
        config.agents["tpl"].tags.should eq(["seed"])
        config.agents["main"].model.should eq("test/model")
        fixture.reloads.should eq(1)
        Platform::Config::CURRENT.get.agents["tpl"].model.should eq("next/model")

        rows = fixture.store.ledger_replay("agent-admin:tpl")
        rows.size.should eq(1)
        rows[0].kind.should eq("agent.updated")
      end
    end

    it "多字段补丁一次性写入（display_name + tags + model）" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        receipt = fixture.admin.update("tpl", {
          "display_name" => JSON::Any.new("Renamed"),
          "tags"         => JSON::Any.new([JSON::Any.new("a"), JSON::Any.new("b")]),
          "model"        => JSON::Any.new("m/1"),
        })
        receipt["changed"].as_a.map(&.as_s).sort!.should eq(["display_name", "model", "tags"])
        config = fixture.config
        config.agents["tpl"].display_name.should eq("Renamed")
        config.agents["tpl"].tags.should eq(["a", "b"])
        config.agents["tpl"].model.should eq("m/1")
      end
    end

    it "补丁里出现 agent_id 一律拒绝（身份不可改）" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        expect_raises(Agents::AgentAdminError, /immutable/) do
          fixture.admin.update("tpl", {"agent_id" => JSON::Any.new("other")})
        end
        fixture.raw.should eq(AgentAdminSpecSupport::CONFIG_YAML)
      end
    end

    it "未知字段与空补丁拒绝（不静默忽略）" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        expect_raises(Agents::AgentAdminError, /unknown patch field/) do
          fixture.admin.update("tpl", {"provider" => JSON::Any.new("x")})
        end
        expect_raises(Agents::AgentAdminError, /at least one field/) do
          fixture.admin.update("tpl", {} of String => JSON::Any)
        end
      end
    end

    it "未知 agent、非法值、缺失 persona_file 拒绝且不写盘" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        expect_raises(Agents::AgentAdminError, /unknown agent/) do
          fixture.admin.update("ghost", {"model" => JSON::Any.new("m/1")})
        end
        expect_raises(Agents::AgentAdminError, /model must be a non-empty/) do
          fixture.admin.update("tpl", {"model" => JSON::Any.new("")})
        end
        expect_raises(Agents::AgentAdminError, /persona_file not found/) do
          fixture.admin.update("tpl", {"persona_file" => JSON::Any.new("nope.md")})
        end
        expect_raises(Agents::AgentAdminError, /invalid tag/) do
          fixture.admin.update("tpl", {"tags" => JSON::Any.new([JSON::Any.new("Bad")])})
        end
        fixture.raw.should eq(AgentAdminSpecSupport::CONFIG_YAML)
        fixture.reloads.should eq(0)
      end
    end

    it "persona_file 相对配置文件目录解析（存在的文件通过）" do
      AgentAdminSpecSupport.with_fixture do |fixture|
        File.write(fixture.root / "persona.md", "persona")
        fixture.admin.update("tpl", {"persona_file" => JSON::Any.new("persona.md")})
        fixture.config.agents["tpl"].persona_file.should eq("persona.md")
      end
    end

    it "reload 拒绝时配置原文整体回滚" do
      AgentAdminSpecSupport.with_fixture(:reject) do |fixture|
        before = fixture.raw
        expect_raises(Agents::AgentAdminError, /config rejected by reload/) do
          fixture.admin.update("tpl", {"model" => JSON::Any.new("next/model")})
        end
        fixture.raw.should eq(before)
        fixture.store.ledger_replay("agent-admin:tpl").should be_empty
      end
    end
  end
end
