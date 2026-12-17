require "spec"
require "../../src/sebas"
require "file_utils"
require "../../src/admin/ipc/server"
require "../../src/admin/tui/client"
require "../../src/agents/agents"
require "../../src/agents/agent_admin"
require "../../src/platform/config/loader"
require "../../src/sessions/compaction/compactor"
require "../../src/sessions/scheduling/steer"
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/orchestration/approvals/approvals"
require "../../src/orchestration/runs_view"

# #429（M7.3-WP1）IPC 面：sessions.list 的结构化 entries 与 agent 写命令。
# - sessions.list 保留 `sessions` 字符串数组（旧客户端不破），另加 `entries`
#   （契约 tui-agent-view.md §4.2 option B）与 agent_id 过滤；
# - agents.create / agents.update 为写命令，需已握手客户端；事件在事务提交后发布。
def wait_for(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  while Time.instant < deadline
    return true if condition.call
    sleep 10.milliseconds
  end
  false
end

module Sebas
  AGENT_ADMIN_CONFIG = <<-YAML
    session:
      dm_scope: per_channel
    providers:
      zhipu:
        api_key: dummy-key
        base_url: https://example.invalid/v1
    agents:
      main:
        model: test/model
        provider: zhipu
      tpl:
        model: tpl/model
        provider: zhipu
        display_name: Template
        tags: [seed]
    YAML

  # 临时数据目录：store + agents 根 + config.yaml + AgentAdmin（reload 走真校验）
  class AgentAdminIPCFixture
    getter store : ::Sebas::Platform::Store::Store
    getter server : Admin::IPC::Server
    getter admin : ::Sebas::Agents::AgentAdmin
    getter registry : ::Sebas::Agents::AgentRegistry
    getter config_path : Path
    getter data_dir : Path
    getter old_config : ::Sebas::Platform::Config::Config

    def initialize(@reject_reload : Bool = false)
      @data_dir = Path[Dir.tempdir, "sebas-agent-admin-ipc", Random::Secure.hex(4)]
      Dir.mkdir_p(@data_dir)
      @store = ::Sebas::Platform::Store::Store.new(@data_dir / "sebas.db")
      @registry = ::Sebas::Agents::AgentRegistry.new(@data_dir / "agents")
      Dir.mkdir_p(@registry.root)
      {"main", "tpl"}.each do |id|
        dir = @registry.root / id
        Dir.mkdir_p(dir)
        File.write(dir / "SOUL.md", "template soul for #{id}")
      end
      @config_path = @data_dir / "config.yaml"
      File.write(@config_path, AGENT_ADMIN_CONFIG)
      @old_config = ::Sebas::Platform::Config::CURRENT.get
      reload_config
      @admin = ::Sebas::Agents::AgentAdmin.new(@registry, @store, @config_path) do
        if @reject_reload
          {"accepted" => JSON::Any.new(false), "errors" => JSON::Any.new([JSON::Any.new("rejected by spec")])}
        else
          reload_config
          {"accepted" => JSON::Any.new(true), "errors" => JSON::Any.new([] of JSON::Any)}
        end
      end
      @server = Admin::IPC::Server.new(@store, @data_dir, port: 0) { {} of String => JSON::Any }
      @server.agent_admin = @admin
      @server.template_registry = @registry
      @server.listen
    end

    def client : Admin::TUI::Client
      c = Admin::TUI::Client.new(@server.discovery_path)
      c.handshake
      c
    end

    def config : ::Sebas::Platform::Config::Config
      ::Sebas::Platform::Config::Loader.load(@config_path, @config_path.parent)
    end

    def close
      @server.close
      ::Sebas::Platform::Config::CURRENT.set(@old_config)
      @store.close
      FileUtils.rm_rf(@data_dir) if Dir.exists?(@data_dir)
    end

    private def reload_config
      raw = File.read(@config_path)
      config = ::Sebas::Platform::Config::Loader.from_content(raw, @config_path.parent)
      ::Sebas::Platform::Config::CURRENT.set(config)
    end
  end

  describe "IPC：sessions.list entries 与 agent 写命令（#429）" do
    it "sessions.list 返回 entries（agent_id/kind/status/last_active_at）且 sessions 数组不变" do
      fixture = AgentAdminIPCFixture.new
      begin
        store = fixture.store
        store.db.exec(
          "INSERT INTO sessions (session_key, agent_id, kind, status, last_active_at, created_at) VALUES (?, ?, ?, 'active', ?, ?)",
          "agent:worker:mail:user:p1", "worker", "user", "2026-02-01T00:00:00Z", "2026-02-01T00:00:00Z")

        client = Admin::TUI::Client.new(fixture.server.discovery_path)
        client.handshake
        default = client.request("sessions.list").should_not be_nil
        payload = default["payload"]
        payload["sessions"].as_a.map(&.as_s).should eq(["agent:worker:mail:user:p1"])
        entry = payload["entries"].as_a.first
        entry["session_key"].as_s.should eq("agent:worker:mail:user:p1")
        entry["agent_id"].as_s.should eq("worker")
        entry["kind"].as_s.should eq("user")
        entry["status"].as_s.should eq("active")
        entry["last_active_at"].as_s.should eq("2026-02-01T00:00:00Z")
        entry["archived_path"].as_s?.should be_nil

        # agent_id 过滤：命中与不命中
        hit = client.request("sessions.list", {"agent_id" => JSON::Any.new("worker")}).should_not be_nil
        hit["payload"]["sessions"].as_a.size.should eq(1)
        miss = client.request("sessions.list", {"agent_id" => JSON::Any.new("ghost")}).should_not be_nil
        miss["payload"]["sessions"].as_a.should be_empty
        client.close
      ensure
        fixture.close
      end
    end

    it "agents.create：认证写命令 → 回执 + 配置落盘 + 事件在提交后发布" do
      fixture = AgentAdminIPCFixture.new
      begin
        client = Admin::TUI::Client.new(fixture.server.discovery_path)
        client.handshake
        client.request("events.subscribe")
        wait_for { fixture.server.tap.subscriber_count == 1 }.should be_true

        receipt = client.request("agents.create", {
          "template"     => JSON::Any.new("tpl"),
          "agent_id"     => JSON::Any.new("worker"),
          "display_name" => JSON::Any.new("Worker"),
          "tags"         => JSON::Any.new([JSON::Any.new("ops")]),
        }).should_not be_nil
        receipt["payload"]["agent_id"].as_s.should eq("worker")
        receipt["payload"]["template"].as_s.should eq("tpl")

        Dir.exists?(fixture.registry.root / "worker").should be_true
        config = fixture.config
        config.agents["worker"].model.should eq("tpl/model")
        config.agents["worker"].display_name.as(String).should eq("Worker")
        config.agents["main"].model.should eq("test/model")

        created = client.read_response(3.seconds) { |frame| frame["type"]?.try(&.as_s?) == "event.agent.created" }
        created.should_not be_nil
        created_event = created || raise "missing event.agent.created"
        created_event["payload"]["agent_id"].as_s.should eq("worker")
        created_event["payload"]["template"].as_s.should eq("tpl")

        rows = fixture.store.ledger_replay("agent-admin:worker")
        rows.map(&.kind).should contain("agent.created")
        client.close
      ensure
        fixture.close
      end
    end

    it "agents.update：只改显式字段并发布 agent.updated；非法 patch 拒绝" do
      fixture = AgentAdminIPCFixture.new
      begin
        client = Admin::TUI::Client.new(fixture.server.discovery_path)
        client.handshake
        client.request("events.subscribe")
        wait_for { fixture.server.tap.subscriber_count == 1 }.should be_true

        receipt = client.request("agents.update", {
          "agent_id" => JSON::Any.new("main"),
          "patch"    => JSON::Any.new({
            "display_name" => JSON::Any.new("主号"),
          } of String => JSON::Any),
        }).should_not be_nil
        receipt["payload"]["changed"].as_a.map(&.as_s).should eq(["display_name"])
        fixture.config.agents["main"].display_name.as(String).should eq("主号")
        fixture.config.agents["main"].model.should eq("test/model")

        updated = client.read_response(3.seconds) { |frame| frame["type"]?.try(&.as_s?) == "event.agent.updated" }
        updated.should_not be_nil
        updated_event = updated || raise "missing event.agent.updated"
        updated_event["payload"]["changed"].as_a.map(&.as_s).should eq(["display_name"])

        # category（M9.5 扩展）：设置/中文（Unicode 词法裁决）/清除
        category_receipt = client.request("agents.update", {
          "agent_id" => JSON::Any.new("main"),
          "patch"    => JSON::Any.new({
            "category" => JSON::Any.new("实验组"),
          } of String => JSON::Any),
        }).should_not be_nil
        category_receipt["payload"]["changed"].as_a.map(&.as_s).should eq(["category"])
        fixture.config.agents["main"].category.as(String).should eq("实验组")

        dashes = client.request("agents.update", {
          "agent_id" => JSON::Any.new("main"),
          "patch"    => JSON::Any.new({
            "category" => JSON::Any.new("---"),
          } of String => JSON::Any),
        }).should_not be_nil
        dashes["error"].as_s.should contain("category")

        cleared = client.request("agents.update", {
          "agent_id" => JSON::Any.new("main"),
          "patch"    => JSON::Any.new({
            "category" => JSON::Any.new(""),
          } of String => JSON::Any),
        }).should_not be_nil
        cleared["payload"]["changed"].as_a.map(&.as_s).should eq(["category"])
        fixture.config.agents["main"].category.should be_nil

        # agent_id 在 patch 内 → 拒绝（agent_id 不可变）
        rejected = client.request("agents.update", {
          "agent_id" => JSON::Any.new("main"),
          "patch"    => JSON::Any.new({
            "agent_id" => JSON::Any.new("other"),
          } of String => JSON::Any),
        }).should_not be_nil
        rejected["error"].as_s.should contain("agent_id")

        # 未知字段不被静默忽略
        unknown = client.request("agents.update", {
          "agent_id" => JSON::Any.new("main"),
          "patch"    => JSON::Any.new({
            "model"    => JSON::Any.new("next/model"),
            "surprise" => JSON::Any.new("x"),
          } of String => JSON::Any),
        }).should_not be_nil
        unknown["error"].as_s.should contain("surprise")
        fixture.config.agents["main"].model.should eq("test/model")
        client.close
      ensure
        fixture.close
      end
    end

    it "agents.create：reload 拒绝时回滚（不留目录/配置），错误帧返回原因" do
      fixture = AgentAdminIPCFixture.new(reject_reload: true)
      begin
        client = Admin::TUI::Client.new(fixture.server.discovery_path)
        client.handshake
        result = client.request("agents.create", {
          "template" => JSON::Any.new("tpl"),
          "agent_id" => JSON::Any.new("worker"),
        }).should_not be_nil
        result["error"].as_s.should contain("config rejected by reload")
        Dir.exists?(fixture.registry.root / "worker").should be_false
        File.read(fixture.config_path).should_not contain("worker")
        client.close
      ensure
        fixture.close
      end
    end

    it "agents.create：重复 agent_id 不覆盖既有目录" do
      fixture = AgentAdminIPCFixture.new
      begin
        client = Admin::TUI::Client.new(fixture.server.discovery_path)
        client.handshake
        first = client.request("agents.create", {
          "template" => JSON::Any.new("tpl"),
          "agent_id" => JSON::Any.new("worker"),
        }).should_not be_nil
        first["payload"]["agent_id"].as_s.should eq("worker")

        duplicate = client.request("agents.create", {
          "template" => JSON::Any.new("tpl"),
          "agent_id" => JSON::Any.new("worker"),
        }).should_not be_nil
        duplicate["error"].as_s.should contain("already exists")
        client.close
      ensure
        fixture.close
      end
    end

    it "agents.create：未握手客户端被拒（写命令需要认证）" do
      fixture = AgentAdminIPCFixture.new
      begin
        raw = TCPSocket.new("127.0.0.1", fixture.server.port)
        raw.sync = true
        raw.read_timeout = 3.seconds
        raw.flush_on_newline = true
        raw.puts(JSON::Any.new({
          "type"     => JSON::Any.new("agents.create"),
          "id"       => JSON::Any.new("no-auth"),
          "template" => JSON::Any.new("tpl"),
          "agent_id" => JSON::Any.new("worker"),
        }).to_json)
        line = raw.gets.should_not be_nil
        frame = JSON.parse(line)
        frame["error"].as_s.should contain("handshake required")
        raw.close
        Dir.exists?(fixture.registry.root / "worker").should be_false
      ensure
        fixture.close
      end
    end
  end
end
