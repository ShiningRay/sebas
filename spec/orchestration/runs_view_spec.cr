require "spec"
require "file_utils"
require "http/client"
require "../../src/orchestration/runs_view"
require "../../src/orchestration/engine"
require "../../src/tools/executor"
require "../../src/platform/store/store"
require "../../src/admin/http/server"
require "../../src/admin/ipc/server"
require "../../src/admin/tui/client"
require "../../src/platform/bus/bus"

class NoopTool < ::Sebas::Tools::Tool
  def initialize
    super("noop.hit", "does nothing", ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    ::Sebas::Tools::ToolResult.success("noop")
  end
end

def runs_tmp_store
  dir = Path[Dir.tempdir, "sebas-runs-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def runs_workflow(id : String) : ::Sebas::Orchestration::DSL::Workflow
  ::Sebas::Orchestration::DSL::Workflow.new(id, "t", true,
    ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}"),
    [::Sebas::Orchestration::DSL::Action.new("act", "noop.hit", "{}", "", "", "", 300)], nil)
end

def wait_for(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 20.milliseconds
  end
  condition.call
end

module Sebas
  describe "runs view API (M2-WP6)" do
    it "lists workflow runs and replays event order (§14 M2 验收第 4 条 runs 回放审计)" do
      store = runs_tmp_store
      registry = ::Sebas::Tools::Registry.new
      registry.register(NoopTool.new)
      ledger = ::Sebas::Orchestration::Ledger.new(store)
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new), ledger: ledger)
      wf = runs_workflow("wf-audit")
      engine.register(wf)
      view = ::Sebas::Orchestration::RunsView.new(store, ledger)

      view.list.should be_empty # 无 run 时空列表

      engine.run_sync(wf, "evt-audit-1")
      runs = view.list
      runs.size.should eq(1)
      JSON.parse(runs.first.to_json)["run_id"].as_s.should eq("run:wf-audit:evt-audit-1")

      detail = view.get("run:wf-audit:evt-audit-1").should_not be_nil
      detail_json = JSON.parse(detail.to_json)
      detail_json["task_status"].as_s.should eq("done")
      detail_json["event_count"].as_i64.should be > 0

      # 事件序回放（审计口径：按 ledger id 单调展示，执行序可重放）
      kinds = detail_json["events"].as_a.map { |e| JSON.parse(e.as_s)["kind"].as_s }
      kinds.should eq(["run.start", "action.start", "action.done", "run.done"])

      # 不存在的 run → nil（HTTP 404 口径）
      view.get("run:missing:x").should be_nil
      store.close
    end

    it "serves runs.list/runs.get over HTTP with auth (面板消费口径)" do
      store = runs_tmp_store
      registry = ::Sebas::Tools::Registry.new
      registry.register(NoopTool.new)
      ledger = ::Sebas::Orchestration::Ledger.new(store)
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new), ledger: ledger)
      wf = runs_workflow("wf-http")
      engine.register(wf)
      engine.run_sync(wf, "evt-http-1")
      view = ::Sebas::Orchestration::RunsView.new(store, ledger)

      bus = ::Sebas::Platform::Bus::Bus.new(8)
      server = ::Sebas::Admin::HTTP::Server.new(::Sebas::Channels::Registry.new,
        ::Sebas::Admin::IPC::EventTap.new, "127.0.0.1", 0, "token", "tok", view) do
        {"accepted" => JSON::Any.new(true)} of String => JSON::Any
      end
      server.listen
      begin
        headers = HTTP::Headers{"Authorization" => "Bearer tok"}
        list = HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/runs.list", headers: headers)
        list.status_code.should eq(200)
        JSON.parse(list.body)["runs"].as_a.size.should eq(1)

        # state 过滤（M9.2-WP4 #711）：terminal 三列 + 非法值 400
        terminal = HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/runs.list?state=terminal", headers: headers)
        terminal.status_code.should eq(200)
        terminal_rows = JSON.parse(terminal.body)["runs"].as_a
        terminal_rows.size.should eq(1)
        JSON.parse(terminal_rows.first.to_json)["updated_at"].as_s.should_not be_empty
        HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/runs.list?state=bogus",
          headers: headers).status_code.should eq(400)

        get = HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/runs.get?run_id=run:wf-http:evt-http-1",
          headers: headers)
        get.status_code.should eq(200)
        JSON.parse(get.body)["task_status"].as_s.should eq("done")

        # 关联投影经真实 HTTP 透出：workflow / trigger_event_id 由 run_id 解析；
        # run_sync 的 payload 不记归属会话 → session 显式 null，forks 空数组。
        body = JSON.parse(get.body)
        body["workflow"].as_s.should eq("wf-http")
        body["trigger_event_id"].as_s.should eq("evt-http-1")
        body["session"].raw.should be_nil
        body["forks"].as_a.should be_empty
        body["replay_of"].raw.should be_nil

        # 归属会话落库（engine.start 路径）：tasks.payload.session 原样透出。
        store.create_task("run:wf-http:webhook:hooks:k9", "run",
          payload: {workflow: "wf-http", session: "agent:main:hooks:webhook:test-ping"}.to_json)
        linked = HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/runs.get?run_id=run:wf-http:webhook:hooks:k9",
          headers: headers)
        linked.status_code.should eq(200)
        linked_body = JSON.parse(linked.body)
        linked_body["session"].as_s.should eq("agent:main:hooks:webhook:test-ping")
        linked_body["trigger_event_id"].as_s.should eq("webhook:hooks:k9")

        missing = HTTP::Client.get("http://127.0.0.1:#{server.port}/api/v1/runs.get?run_id=run:nope",
          headers: headers)
        missing.status_code.should eq(404)
      ensure
        server.close
        bus.close
      end
    end

    it "serves runs.list/runs.get over IPC" do
      store = runs_tmp_store
      registry = ::Sebas::Tools::Registry.new
      registry.register(NoopTool.new)
      ledger = ::Sebas::Orchestration::Ledger.new(store)
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new), ledger: ledger)
      wf = runs_workflow("wf-ipc")
      engine.register(wf)
      engine.run_sync(wf, "evt-ipc-1")
      view = ::Sebas::Orchestration::RunsView.new(store, ledger)

      server = ::Sebas::Admin::IPC::Server.new(store, Path[Dir.tempdir, "sebas-runs-spec", Random::Secure.hex(4)],
        port: 0, runs_view: view) do
        {"accepted" => JSON::Any.new(true)} of String => JSON::Any
      end
      server.listen
      begin
        client = ::Sebas::Admin::TUI::Client.new(server.discovery_path)
        client.handshake
        list = client.request("runs.list").should_not be_nil
        JSON.parse(list.to_json)["payload"]["runs"].as_a.size.should eq(1)

        # state 过滤（M9.2-WP4 #711）：IPC 与 HTTP 同语义
        terminal = client.request("runs.list", {"state" => JSON::Any.new("terminal")}).should_not be_nil
        JSON.parse(terminal.to_json)["payload"]["runs"].as_a.size.should eq(1)
        invalid = client.request("runs.list", {"state" => JSON::Any.new("bogus")}).should_not be_nil
        invalid["error"].as_s.should contain("invalid state")

        get = client.request("runs.get", {"run_id" => JSON::Any.new("run:wf-ipc:evt-ipc-1")}).should_not be_nil
        get["payload"]["task_status"].as_s.should eq("done")
        # 关联字段在 IPC 与 HTTP 同形状（同一 RunsView 实例）
        get["payload"]["workflow"].as_s.should eq("wf-ipc")
        get["payload"]["trigger_event_id"].as_s.should eq("evt-ipc-1")
        get["payload"]["session"].raw.should be_nil
        get["payload"]["forks"].as_a.should be_empty
        client.close
      ensure
        server.close
        store.close
      end
    end

    it "关联投影：归属会话 / 触发事件 / fork 谱系 / 重放（run → session / fork）" do
      store = runs_tmp_store
      ledger = ::Sebas::Orchestration::Ledger.new(store)
      view = ::Sebas::Orchestration::RunsView.new(store, ledger)
      run_id = "run:wf-links:webhook:hooks:k1"
      store.record_intent(run_id, "workflow_run", "wf-links")
      store.create_task(run_id, "run",
        payload: {workflow: "wf-links", session: "agent:main:hooks:webhook:test-ping"}.to_json)

      # run 派生的 fork：expectations.parent_task_id = run_id，成员是 fork_child 任务。
      fork_id = "fork:abc123"
      store.insert_expectation(::Sebas::Orchestration::Fork::ExpectationRow.new(
        id: "join:#{fork_id}", members_final: 1, fork_id: fork_id,
        parent_task_id: run_id, parent_session: "agent:main:hooks:webhook:test-ping",
        mode: "allSettled", deadline: "2026-12-21T00:00:00Z",
        members: ["#{fork_id}:1", "#{fork_id}:2"].to_json,
        settled_count: 1, status: "open", result: nil,
        created_at: "2026-12-21T00:00:00Z", updated_at: "2026-12-21T00:00:00Z"))
      store.create_task("#{fork_id}:1", "fork_child", parent_id: run_id, owner_task_id: run_id)
      store.complete_task("#{fork_id}:1", "done-1")

      # 列表（all）：条目带 workflow / trigger_event_id / session，不展开 fork 明细。
      list_row = view.list("all").map(&.as_h).find! { |row| row["run_id"].as_s == run_id }
      list_row["workflow"].as_s.should eq("wf-links")
      list_row["trigger_event_id"].as_s.should eq("webhook:hooks:k1")
      list_row["session"].as_s.should eq("agent:main:hooks:webhook:test-ping")

      # unfinished 段（intents 口径）同样补出归属会话。
      unfinished = view.list.map(&.as_h).find! { |row| row["run_id"].as_s == run_id }
      unfinished["session"].as_s.should eq("agent:main:hooks:webhook:test-ping")

      detail_hash = view.get(run_id).should_not be_nil
      detail = JSON.parse(detail_hash.to_json)
      detail["session"].as_s.should eq("agent:main:hooks:webhook:test-ping")
      detail["workflow"].as_s.should eq("wf-links")
      detail["trigger_event_id"].as_s.should eq("webhook:hooks:k1")
      detail["replay_of"].raw.should be_nil
      detail["attempt"].raw.should be_nil

      forks = detail["forks"].as_a
      forks.size.should eq(1)
      fork = forks.first
      fork["fork_id"].as_s.should eq(fork_id)
      fork["parent_session"].as_s.should eq("agent:main:hooks:webhook:test-ping")
      members = fork["members"].as_a
      members.size.should eq(2)
      members[0]["task_id"].as_s.should eq("#{fork_id}:1")
      members[0]["status"].as_s.should eq("done")
      members[0]["session_key"].as_s.should eq("agent:main:internal:fork:#{fork_id}:1")
      # 成员尚未落任务行：status 显式 null，会话键仍按同一派生口径给出。
      members[1]["status"].raw.should be_nil
      members[1]["session_key"].as_s.should eq("agent:main:internal:fork:#{fork_id}:2")

      # 重放 run：trigger_event_id 剥离 :replay:<n>，谱系取 payload 的 replay_of/attempt。
      replay_id = "#{run_id}:replay:1"
      store.create_task(replay_id, "run", parent_id: run_id,
        payload: {workflow: "wf-links", session: "agent:main:hooks:webhook:test-ping",
                  replay_of: run_id, attempt: 1}.to_json)
      replay_hash = view.get(replay_id).should_not be_nil
      replay = JSON.parse(replay_hash.to_json)
      replay["trigger_event_id"].as_s.should eq("webhook:hooks:k1")
      replay["replay_of"].as_s.should eq(run_id)
      replay["attempt"].as_i64.should eq(1)

      # 旧 run（payload 无 session 键）与非 run: 形状的任务 id：显式 null，不编造。
      legacy_id = "run:wf-legacy:cron:wf-legacy:1"
      store.create_task(legacy_id, "run", payload: {workflow: "wf-legacy"}.to_json)
      legacy_hash = view.get(legacy_id).should_not be_nil
      legacy = JSON.parse(legacy_hash.to_json)
      legacy["session"].raw.should be_nil
      legacy["trigger_event_id"].as_s.should eq("cron:wf-legacy:1")
      legacy["forks"].as_a.should be_empty

      store.create_task("task-plain", "run")
      plain_hash = view.get("task-plain").should_not be_nil
      plain = JSON.parse(plain_hash.to_json)
      plain["workflow"].raw.should be_nil
      plain["trigger_event_id"].raw.should be_nil
      store.close
    end
  end
end
