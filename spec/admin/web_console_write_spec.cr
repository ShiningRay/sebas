require "spec"
require "../../src/sebas"
require "file_utils"
require "json"
require "http/client"
require "../../src/admin/service/commands"
require "../../src/admin/http/server"
require "../../src/admin/ipc/server"
require "../../src/admin/ipc/metrics_registry"
require "../../src/admin/commitment_admin"
require "../../src/admin/web/assets"
require "../../src/platform/store/store"
require "../../src/platform/config/loader"
require "../../src/platform/config/schema"
require "../../src/agents/agents"
require "../../src/agents/agent_admin"
require "../../src/orchestration/approvals/approvals"
require "../../src/channels/registry"
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/sessions/compaction/compactor"
require "../../src/sessions/scheduling/steer"

# 管理台写路径（M9.1-WP6 #682 · 契约 web-agent-console.md §5）。
#
# 三层断言：
# 1) 传输层真往返——写命令无 token 401；`agent_id` 进补丁、未知字段、缺参数都有
#    可读原文错误，且错误体是服务端 `Result.error` 而非前端编造。
# 2) 服务层语义——`agents.update` 只更新显式字段，未列字段保持原值。
# 3) 资产不变量——写面板挂载点、纯函数导出与「失败保留草稿」的实现都在前端
#    资产里；token 仍只经 Authorization 头，不进 URL/存储。

private WRITE_CONFIG_YAML = <<-YAML
  agents:
    main:
      model: "test/model"
    tpl:
      model: "tpl/model"
      display_name: "Template"
      tags:
        - seed
  YAML

private WRITE_TOKEN = "tok-write"

private class WriteFixture
  getter root : Path
  getter store : ::Sebas::Platform::Store::Store
  getter server : ::Sebas::Admin::HTTP::Server
  getter admin : ::Sebas::Agents::AgentAdmin
  getter commitment_admin : ::Sebas::Admin::CommitmentAdmin
  getter registry : ::Sebas::Agents::AgentRegistry
  getter config_path : Path
  @previous : ::Sebas::Platform::Config::Config

  def initialize
    @previous = ::Sebas::Platform::Config::CURRENT.get
    @root = Path[Dir.tempdir, "sebas-web-write-spec", Random::Secure.hex(6)]
    FileUtils.mkdir_p(@root)
    @store = ::Sebas::Platform::Store::Store.new(@root / "sebas.db")
    @registry = ::Sebas::Agents::AgentRegistry.new(@root / "agents")
    write_template("main", "main soul\n")
    write_template("tpl", "template soul\n")
    @config_path = @root / "config.yaml"
    File.write(@config_path, WRITE_CONFIG_YAML)
    ::Sebas::Platform::Config::CURRENT.set(
      ::Sebas::Platform::Config::Loader.from_content(WRITE_CONFIG_YAML, @root))
    @admin = ::Sebas::Agents::AgentAdmin.new(@registry, @store, @config_path) { reload_config }
    commands = ::Sebas::Admin::Service::Commands.new(@store, @root)
    commands.agent_admin = @admin
    commands.approvals_center = ::Sebas::Orchestration::Approvals::Center.new(@store)
    @server = ::Sebas::Admin::HTTP::Server.new(::Sebas::Channels::Registry.new,
      ::Sebas::Admin::IPC::EventTap.new, "127.0.0.1", 0, "token", WRITE_TOKEN) do
      {} of String => JSON::Any
    end
    @server.commands = commands
    @commitment_admin = ::Sebas::Admin::CommitmentAdmin.new(@store)
    @server.commitment_admin = @commitment_admin
    @server.listen
  end

  def close : Nil
    @server.close
    @store.close
    ::Sebas::Platform::Config::CURRENT.set(@previous)
  end

  def post(path : String, body : String, token : String? = WRITE_TOKEN) : ::HTTP::Client::Response
    headers = HTTP::Headers{"Content-Type" => "application/json"}
    headers["Authorization"] = "Bearer #{token}" if token
    ::HTTP::Client.post("http://127.0.0.1:#{@server.port}#{path}", headers: headers, body: body)
  end

  def get(path : String, token : String? = WRITE_TOKEN) : ::HTTP::Client::Response
    headers = HTTP::Headers{"Content-Type" => "application/json"}
    headers["Authorization"] = "Bearer #{token}" if token
    ::HTTP::Client.get("http://127.0.0.1:#{@server.port}#{path}", headers: headers)
  end

  private def reload_config : Hash(String, JSON::Any)
    ::Sebas::Platform::Config::CURRENT.set(
      ::Sebas::Platform::Config::Loader.from_content(File.read(@config_path), @config_path.parent))
    {"accepted" => JSON::Any.new(true), "errors" => JSON::Any.new([] of JSON::Any)} of String => JSON::Any
  end

  private def write_template(id : String, soul : String) : Nil
    dir = @registry.root / id
    FileUtils.mkdir_p(dir)
    File.write(dir / "SOUL.md", soul)
  end
end

private def with_write_fixture(&)
  fixture = WriteFixture.new
  begin
    yield fixture
  ensure
    fixture.close
  end
end

module Sebas
  describe "Web console write path (M9.1-WP6 #682)" do
    describe "agents.update 校验与原文错误" do
      it "agent_id 进补丁被拒，错误体是服务端原文" do
        with_write_fixture do |fixture|
          response = fixture.post("/api/v1/agents.update",
            %({"agent_id": "tpl", "patch": {"agent_id": "other"}}))
          response.status_code.should eq 400
          JSON.parse(response.body)["error"].as_s.should contain "immutable"
        end
      end

      it "未知字段、空补丁、未知 agent 都是 400 可读错误" do
        with_write_fixture do |fixture|
          unknown = fixture.post("/api/v1/agents.update",
            %({"agent_id": "tpl", "patch": {"nope": 1}}))
          unknown.status_code.should eq 400
          JSON.parse(unknown.body)["error"].as_s.should contain "unknown patch field"

          empty = fixture.post("/api/v1/agents.update", %({"agent_id": "tpl", "patch": {}}))
          empty.status_code.should eq 400
          JSON.parse(empty.body)["error"].as_s.should contain "at least one field"

          missing = fixture.post("/api/v1/agents.update",
            %({"agent_id": "ghost", "patch": {"display_name": "x"}}))
          missing.status_code.should eq 400
          JSON.parse(missing.body)["error"].as_s.should contain "unknown agent"
        end
      end

      it "只更新显式字段：display_name 变、model 与 tags 不动，receipt.changed 只列一处" do
        with_write_fixture do |fixture|
          receipt = fixture.admin.create("tpl", "worker", display_name: "Worker", tags: ["ops"])
          receipt["agent_id"].as_s.should eq "worker"

          response = fixture.post("/api/v1/agents.update",
            %({"agent_id": "worker", "patch": {"display_name": "Worker 2"}}))
          response.status_code.should eq 200
          payload = JSON.parse(response.body)
          payload["changed"].as_a.map(&.as_s).should eq ["display_name"]

          listed = fixture.get("/api/v1/agents.list")
          agent = JSON.parse(listed.body)["agents"].as_a.find { |entry| entry["id"].as_s == "worker" }
          agent ||= raise "worker missing from agents.list"
          agent["display_name"].as_s.should eq "Worker 2"
          agent["model"].as_s.should eq "tpl/model"
          agent["tags"].as_a.map(&.as_s).should eq ["ops"]
        end
      end

      it "agents.create/update 写 avatar 全链（Q9 写放开）：list 暴露 avatar/avatar_kind" do
        with_write_fixture do |fixture|
          response = fixture.post("/api/v1/agents.create",
            %({"agent_id": "worker", "avatar": "🦊"}))
          response.status_code.should eq 200

          listed = fixture.get("/api/v1/agents.list")
          agent = JSON.parse(listed.body)["agents"].as_a.find { |entry| entry["id"].as_s == "worker" }
          agent ||= raise "worker missing from agents.list"
          agent["avatar"].as_s.should eq "🦊"
          agent["avatar_kind"].as_s.should eq "emoji"

          updated = fixture.post("/api/v1/agents.update",
            %({"agent_id": "worker", "patch": {"avatar": "https://example.com/a.png"}}))
          updated.status_code.should eq 200
          relisted = JSON.parse(fixture.get("/api/v1/agents.list").body)["agents"].as_a
          changed = relisted.find { |entry| entry["id"].as_s == "worker" }
          changed ||= raise "worker missing"
          changed["avatar"].as_s.should eq "https://example.com/a.png"
          changed["avatar_kind"].as_s.should eq "url"
        end
      end

      it "agents.create 缺模板改走从零建档（2026-12-19 裁决）：200 且回执 template 空" do
        with_write_fixture do |fixture|
          response = fixture.post("/api/v1/agents.create", %({"agent_id": "worker"}))
          response.status_code.should eq 200
          payload = JSON.parse(response.body)
          payload["template"].as_s.should be_empty
          payload["agent_id"].as_s.should eq "worker"

          listed = fixture.get("/api/v1/agents.list")
          agent = JSON.parse(listed.body)["agents"].as_a.find { |entry| entry["id"].as_s == "worker" }
          agent ||= raise "worker missing from agents.list"
          agent["model"].as_s.should_not be_empty # 缺省继承 main，过 Loader 校验
        end
      end
    end

    describe "approvals 决策" do
      it "无 token 401；带 token 但无待决时 404 且错误可读" do
        with_write_fixture do |fixture|
          fixture.post("/api/v1/approvals.approve", %({"id": "approval:x"}), token: nil)
            .status_code.should eq 401

          response = fixture.post("/api/v1/approvals.approve", %({"id": "approval:none"}))
          response.status_code.should eq 404
          JSON.parse(response.body)["error"].as_s.should contain "no pending approval"
        end
      end
    end

    describe "today.dayend" do
      it "非法 op 与未知承诺返回可读错误" do
        with_write_fixture do |fixture|
          code, body = fixture.commitment_admin.handle("commitments.create",
            JSON.parse(%({"outcome": "交付周报", "next_wake_at": "2026-12-15T09:00:00Z"})))
          code.should eq 200
          id = JSON.parse(body)["commitment"]["id"].as_s

          bad = fixture.post("/api/v1/today.dayend", %({"id": "#{id}", "op": "napping"}))
          bad.status_code.should eq 400
          JSON.parse(bad.body)["error"].as_s.should contain "complete/reschedule/narrow/to_inbox"

          missing = fixture.post("/api/v1/today.dayend", %({"id": "nope", "op": "complete"}))
          missing.status_code.should eq 404
          JSON.parse(missing.body)["error"].as_s.should contain "commitment not found"
        end
      end
    end

    describe "前端资产不变量" do
      it "写面板与纯函数都在嵌入资产里，且 token 只走 Authorization 头" do
        js = ::Sebas::Admin::Web::Assets::FILES["/assets/app.js"].body
        html = ::Sebas::Admin::Web::Assets::FILES["/"].body
        %w[agentPatch modelGroups serverErrorText todayActions approvalRequest]
          .each { |name| js.should contain("export function #{name}") }
        %w[agent-form agent-id agent-template agent-model agent-form-error today]
          .each { |id| html.should contain(%(id="#{id}")) }
        # 写失败保留草稿：提交函数在失败分支只回显错误、不重置表单值。
        js.should contain("服务端原文回显")
        # 审批行内错误槽：无待决/决策失败在行内呈现，不退化成全局状态条。
        js.should contain(%(el("p", "approval-error")))
        js.should_not contain("localStorage")
        js.matches?(/fetch\([^)]*token=/i).should be_false
      end
    end
  end
end
