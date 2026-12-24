# frozen_string_literal: true

# spec-external-ok: 隔离实例验收，仅在临时目录、临时 SQLite 与本地回环 HTTP 运行，不访问外部服务
require "spec"
require "file_utils"
require "http/client"
require "json"
require "log/spec"
require "../support/m11_7_acceptance_support"
require "../../src/orchestration/workflow_directory"

module Sebas
  describe "M11.7 无人值守 run 终态封口独立验收（#1214，隔离实例）" do
    it "E1/E5/E9 cron 终态封口、sessions.list/read 与重复投递不刷新" do
      dir = M117Acc.tmp_dir("e1")
      M117Acc.write_fork_workflow(dir, "m117-e1")
      config = M117Acc.config(1)
      provider = M117Provider.new("fake/main")
      provider.summary = "M117 E1 摘要"
      M117Acc.with_gateway(config, dir, provider) do |gateway|
        wf = M117Acc.unwrap(gateway.engine.workflows["m117-e1"]?)
        session = "agent:main:engine:orchestration"
        run_id = M117Acc.unwrap(gateway.engine.start(wf, "evt-m117-e1"))
        M117Acc.wait_sealed(gateway, session, 1).should be_true
        M117Acc.wait_done(gateway, run_id).should be_true
        gateway.store.task_status?(run_id).should eq("done")
        provider.compaction_requests.size.should eq(1)

        sealed = gateway.store.sealed_topic_segments(session, 5)
        sealed.size.should eq(1)
        sealed.first.summary_text.should eq("M117 E1 摘要")
        sealed.first.summary_tokens.should_not be_nil
        M117Acc.unwrap(sealed.first.summary_tokens).should be > 0
        sealed.first.last_transcript_id.should eq(M117Acc.unwrap(gateway.store.last_transcript_id(session)))
        gateway.store.open_topic_segment(session).should be_nil
        row = M117Acc.unwrap(gateway.lifecycle_store.get(session))
        row.agent_id.should eq("main")
        row.kind.should eq("user")
        row.status.should eq("dormant")

        # E9 重复投递同一 trigger_event_id 不刷新 last_active_at。
        before = row.last_active_at
        sleep 5.milliseconds
        gateway.engine.start(wf, "evt-m117-e1").should be_nil
        M117Acc.unwrap(gateway.lifecycle_store.get(session)).last_active_at.should eq(before)

        # E9 归属会话出现在 sessions.list，sessions.read 可取回原文。
        listed = M117Acc.unwrap(gateway.ipc.commands.call("sessions.list", {} of String => JSON::Any))
        listed.status.should eq(200)
        entries = M117Acc.unwrap(listed.payload)["entries"].as_a
        entry = M117Acc.unwrap(entries.find { |item| item["session_key"].as_s == session })
        entry["agent_id"].as_s.should eq("main")
        entry["kind"].as_s.should eq("user")
        entry["status"].as_s.should eq("dormant")

        read = M117Acc.unwrap(gateway.ipc.commands.call(
          "sessions.read", {"session_key" => JSON::Any.new(session)}))
        read.status.should eq(200)
        read_entries = M117Acc.unwrap(read.payload)["entries"].as_a
        read_entries.should_not be_empty
        read_entries.any?(&.to_json.includes?("join.report")).should be_true

        # 对照组：session.read / session.topics / session.topic_read 不回归。
        registry = Tools.default_registry(Channels::Registry.new)
        executor = Tools::Executor.new(registry, Channels::Registry.new)
        ctx = Tools::ToolContext.new(session, "engine", "evt-m117-e1", gateway.store)
        sread = executor.run("session.read", JSON.parse("{}"), ctx)
        sread.ok?.should be_true
        sread.output.should contain("join.report")
        topics = executor.run("session.topics", JSON.parse("{}"), ctx)
        topics.ok?.should be_true
        topics.output.should contain("#1")
        topic_read = executor.run("session.topic_read", JSON.parse(%({"seq": 1})), ctx)
        topic_read.ok?.should be_true
        topic_read.output.should contain("join.report")
      end
    end

    it "E2 webhook 经 POST /hooks/<name> 触发，run 终态封口同形" do
      previous_token = ENV["SEBAS_HTTP_TOKEN"]?
      ENV["SEBAS_HTTP_TOKEN"] = "m117-token"
      dir = M117Acc.tmp_dir("e2")
      M117Acc.write_fork_workflow(dir, "m117-e2", webhook: true)
      config = M117Acc.config(1)
      provider = M117Provider.new("fake/main")
      provider.summary = "M117 E2 摘要"
      begin
        M117Acc.with_gateway(config, dir, provider) do |gateway|
          gateway.run
          base = "http://127.0.0.1:#{gateway.http.port}"
          response = HTTP::Client.post("#{base}/hooks/m117-e2", headers: HTTP::Headers{
            "Authorization" => "Bearer m117-token",
          }, body: "{}")
          response.status_code.should eq(202)
          body = JSON.parse(response.body)
          event_id = M117Acc.unwrap(body["event_id"]?.try(&.as_s?))
          run_id = "run:m117-e2:#{event_id}"
          session = "agent:main:hooks:webhook:m117-e2"
          M117Acc.wait_sealed(gateway, session, 1).should be_true
          M117Acc.wait_terminal(gateway, run_id).should be_true
          gateway.store.task_status?(run_id).should eq("done")
          sealed = gateway.store.sealed_topic_segments(session, 5)
          sealed.size.should eq(1)
          sealed.first.summary_text.should eq("M117 E2 摘要")
          sealed.first.last_transcript_id.should eq(M117Acc.unwrap(gateway.store.last_transcript_id(session)))
          gateway.store.open_topic_segment(session).should be_nil
          row = M117Acc.unwrap(gateway.lifecycle_store.get(session))
          row.agent_id.should eq("main")
          row.kind.should eq("user")
          row.status.should eq("dormant")
          provider.compaction_requests.size.should eq(1)
        end
      ensure
        if previous_token
          ENV["SEBAS_HTTP_TOKEN"] = previous_token
        else
          ENV.delete("SEBAS_HTTP_TOKEN")
        end
      end
    end

    it "E3 failed 终态（动作失败）封口恰一次" do
      dir = M117Acc.tmp_dir("e3-failed")
      M117Acc.write_failing_workflow(dir, "m117-e3-fail")
      config = M117Acc.config(1)
      provider = M117Provider.new("fake/main")
      provider.summary = "M117 E3 failed 摘要"
      M117Acc.with_gateway(config, dir, provider) do |gateway|
        wf = M117Acc.unwrap(gateway.engine.workflows["m117-e3-fail"]?)
        session = "agent:main:engine:orchestration"
        run_id = M117Acc.unwrap(gateway.engine.start(wf, "evt-m117-e3-fail"))
        M117Acc.wait_terminal(gateway, run_id).should be_true
        gateway.store.task_status?(run_id).should eq("failed")
        M117Acc.wait_sealed(gateway, session, 1).should be_true
        gateway.store.sealed_topic_segments(session, 5).size.should eq(1)
        gateway.store.sealed_topic_segments(session, 5).first.summary_text.should eq("M117 E3 failed 摘要")
        provider.compaction_requests.size.should eq(1)
        gateway.store.open_topic_segment(session).should be_nil
        gateway.lifecycle_store.get(session).try(&.status).should eq("dormant")
        gateway.store.ledger_replay(run_id).map(&.kind).should contain("action.failed")
      end
    end

    it "E3 stopped 终态（动作间取消）封口恰一次" do
      tool = M117AppendTool.new
      compactor = M117FixedCompactor.new
      outcomes = [] of String
      store, lifecycle, engine, dir = M117Acc.direct_env("e3-stopped", tool)
      begin
        M117Acc.with_config_yaml(<<-YAML) do
          agents:
            main:
              model: fake/main
              compaction:
                idle: { min_tokens: 1 }
                token: { enabled: false }
          YAML
          M117Acc.wire_terminal_seal(engine, store, lifecycle, compactor, outcomes)
          wf = M117Acc.direct_workflow("m117-e3-stopped", action_count: 2)
          engine.register(wf)
          run_id = "run:m117-e3-stopped:evt-m117-e3-stopped"
          tool.on_after_append = -> { engine.cancellations.request(run_id); nil }
          started = M117Acc.unwrap(engine.start(wf, "evt-m117-e3-stopped"))
          wait_for(10.seconds) { store.task_status?(started) == "stopped" }.should be_true
          wait_for(10.seconds) { outcomes.size == 1 }.should be_true
          outcomes.should eq(["sealed"])
          compactor.calls.should eq(1)
          tool.calls.should eq(1)
          sealed = store.sealed_topic_segments("agent:main:engine:orchestration", 5)
          sealed.size.should eq(1)
          sealed.first.summary_text.should eq("m117 终态摘要 1 条")
          store.open_topic_segment("agent:main:engine:orchestration").should be_nil
          lifecycle.get("agent:main:engine:orchestration").try(&.status).should eq("dormant")
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E4 小段：估算 < min_tokens 无摘要直封，压缩器不被调用" do
      dir = M117Acc.tmp_dir("e4")
      M117Acc.write_fork_workflow(dir, "m117-e4")
      config = M117Acc.config(100_000)
      provider = M117Provider.new("fake/main")
      M117Acc.with_gateway(config, dir, provider) do |gateway|
        wf = M117Acc.unwrap(gateway.engine.workflows["m117-e4"]?)
        session = "agent:main:engine:orchestration"
        ::Log.capture("sebas.gateway", :info) do |logs|
          run_id = M117Acc.unwrap(gateway.engine.start(wf, "evt-m117-e4"))
          M117Acc.wait_sealed(gateway, session, 1).should be_true
          M117Acc.wait_done(gateway, run_id).should be_true
          sleep 30.milliseconds
          logs.check(:info, /run-end compaction evaluated run=run:m117-e4:evt-m117-e4 .*result=sealed_small/)
        end
        provider.compaction_requests.should be_empty
        sealed = gateway.store.sealed_topic_segments(session, 5)
        sealed.size.should eq(1)
        sealed.first.summary_text.should be_nil
        sealed.first.summary_tokens.should be_nil
        sealed.first.last_transcript_id.should eq(M117Acc.unwrap(gateway.store.last_transcript_id(session)))
        gateway.store.open_topic_segment(session).should be_nil
        gateway.lifecycle_store.get(session).try(&.status).should eq("dormant")
      end
    end

    it "E5 大段出摘要并触发 session.compact.before/after 各一次" do
      tool = M117AppendTool.new
      compactor = M117FixedCompactor.new
      outcomes = [] of String
      hook_bus, rec = M117Acc.compact_hook_bus
      runner = Sessions::Compaction::CompactionRunner.new(hook_bus)
      store, lifecycle, engine, dir = M117Acc.direct_env("e5", tool)
      begin
        M117Acc.with_config_yaml(<<-YAML) do
          agents:
            main:
              model: fake/main
              compaction:
                idle: { min_tokens: 1 }
                token: { enabled: false }
          YAML
          M117Acc.wire_terminal_seal(engine, store, lifecycle, compactor, outcomes, runner)
          wf = M117Acc.direct_workflow("m117-e5")
          engine.register(wf)
          run_id = M117Acc.unwrap(engine.start(wf, "evt-m117-e5"))
          wait_for(10.seconds) { store.task_status?(run_id) == "done" }.should be_true
          wait_for(10.seconds) { outcomes.size == 1 }.should be_true
          M117Acc.wait_hooks(rec, 2)
          outcomes.should eq(["sealed"])
          rec.hooks_seen.should eq(["session.compact.before", "session.compact.after"])
          compactor.calls.should eq(1)
          sealed = store.sealed_topic_segments("agent:main:engine:orchestration", 5)
          sealed.size.should eq(1)
          sealed.first.summary_text.should eq("m117 终态摘要 1 条")
          sealed.first.summary_tokens.should eq(15)
          sealed.first.last_transcript_id.should eq(M117Acc.unwrap(store.last_transcript_id("agent:main:engine:orchestration")))
          store.open_topic_segment("agent:main:engine:orchestration").should be_nil
          lifecycle.get("agent:main:engine:orchestration").try(&.status).should eq("dormant")
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E6 空段不封保持 open；后续有写入的 run 写进同一段" do
      dir = M117Acc.tmp_dir("e6")
      M117Acc.write_empty_workflow(dir, "m117-empty")
      M117Acc.write_fork_workflow(dir, "m117-write")
      config = M117Acc.config(1)
      provider = M117Provider.new("fake/main")
      M117Acc.with_gateway(config, dir, provider) do |gateway|
        empty_wf = M117Acc.unwrap(gateway.engine.workflows["m117-empty"]?)
        write_wf = M117Acc.unwrap(gateway.engine.workflows["m117-write"]?)
        session = "agent:main:engine:orchestration"
        empty_run = M117Acc.unwrap(gateway.engine.start(empty_wf, "evt-m117-empty"))
        M117Acc.wait_done(gateway, empty_run).should be_true
        open_after_empty = M117Acc.unwrap(gateway.store.open_topic_segment(session))
        gateway.store.sealed_topic_segments(session, 5).should be_empty
        provider.compaction_requests.should be_empty
        provider.other_requests.should eq(0)
        gateway.lifecycle_store.get(session).try(&.status).should eq("active")

        write_run = M117Acc.unwrap(gateway.engine.start(write_wf, "evt-m117-write"))
        M117Acc.wait_sealed(gateway, session, 1).should be_true
        M117Acc.wait_done(gateway, write_run).should be_true
        sealed = gateway.store.sealed_topic_segments(session, 5)
        sealed.size.should eq(1)
        sealed.first.segment_id.should eq(open_after_empty.segment_id)
        sealed.first.first_transcript_id.should eq(open_after_empty.first_transcript_id)
        rows = gateway.store.transcripts(session, sealed.first.first_transcript_id - 1)
          .select { |row| row.id <= sealed.first.last_transcript_id }
        rows.size.should eq(1)
        rows.first.content.should contain("join.report")
        provider.compaction_requests.size.should eq(1)
      end
    end

    it "E7 连续三次有写入的 run 各封一段、段首尾相接无空洞" do
      dir = M117Acc.tmp_dir("e7")
      M117Acc.write_fork_workflow(dir, "m117-e7")
      config = M117Acc.config(1)
      provider = M117Provider.new("fake/main")
      M117Acc.with_gateway(config, dir, provider) do |gateway|
        wf = M117Acc.unwrap(gateway.engine.workflows["m117-e7"]?)
        session = "agent:main:engine:orchestration"
        3.times do |i|
          run_id = M117Acc.unwrap(gateway.engine.start(wf, "evt-m117-e7-#{i + 1}"))
          M117Acc.wait_sealed(gateway, session, i + 1).should be_true
          M117Acc.wait_done(gateway, run_id).should be_true
        end
        sealed = gateway.store.sealed_topic_segments(session, 10).sort_by(&.seq)
        sealed.size.should eq(3)
        sealed.each do |segment|
          rows = gateway.store.transcripts(session, segment.first_transcript_id - 1)
            .select { |row| row.id <= segment.last_transcript_id }
          rows.size.should eq(1)
          rows.first.content.should contain("join.report")
          segment.summary_text.should eq("M11.7 终态摘要")
        end
        (1...sealed.size).each do |i|
          sealed[i].first_transcript_id.should eq(sealed[i - 1].last_transcript_id + 1)
        end
        gateway.store.open_topic_segment(session).should be_nil
        gateway.lifecycle_store.get(session).try(&.status).should eq("dormant")
        provider.compaction_requests.size.should eq(3)
      end
    end

    it "E8 下一次 run 起步开新段，TopicPrefix.build 为摘要列表 + 新 open 段" do
      tool = M117AppendTool.new
      compactor = M117FixedCompactor.new
      outcomes = [] of String
      store, lifecycle, engine, dir = M117Acc.direct_env("e8", tool)
      begin
        M117Acc.with_config_yaml(<<-YAML) do
          agents:
            main:
              model: fake/main
              compaction:
                idle: { min_tokens: 1 }
                token: { enabled: false }
          YAML
          M117Acc.wire_terminal_seal(engine, store, lifecycle, compactor, outcomes)
          wf = M117Acc.direct_workflow("m117-e8")
          engine.register(wf)
          session = "agent:main:engine:orchestration"
          tool.text = "run1 row"
          run1 = M117Acc.unwrap(engine.start(wf, "evt-m117-e8-1"))
          wait_for(10.seconds) { store.task_status?(run1) == "done" }.should be_true
          wait_for(10.seconds) { outcomes.size == 1 }.should be_true
          first = store.sealed_topic_segments(session, 5).first
          first.summary_text.should eq("m117 终态摘要 1 条")

          gate = Channel(Nil).new
          appended = Channel(Nil).new
          tool.text = "run2 row"
          tool.on_after_append = -> { appended.send(nil); nil }
          tool.gate = gate
          run2 = M117Acc.unwrap(engine.start(wf, "evt-m117-e8-2"))
          select
          when appended.receive
          when timeout(5.seconds)
            fail "run2 append did not arrive"
          end
          open = M117Acc.unwrap(store.open_topic_segment(session))
          open.first_transcript_id.should eq(first.last_transcript_id + 1)
          messages = Platform::CLI::TopicPrefix.build("user",
            store.sealed_topic_segments(session, 3), store.transcripts(session),
            open.first_transcript_id, 10)
          messages.size.should eq(2)
          messages[0].content.should contain("m117 终态摘要 1 条")
          messages[1].content.should contain("run2 row")
          messages.none?(&.content.includes?("run1 row")).should be_true

          gate.send(nil)
          wait_for(10.seconds) { store.task_status?(run2) == "done" }.should be_true
          wait_for(10.seconds) { outcomes.size == 2 }.should be_true
          sealed = store.sealed_topic_segments(session, 5).sort_by(&.seq)
          sealed.size.should eq(2)
          sealed[1].first_transcript_id.should eq(sealed[0].last_transcript_id + 1)
          store.open_topic_segment(session).should be_nil
          lifecycle.get(session).try(&.status).should eq("dormant")
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E10 workflow.agent 非 main：webhook 与 cron 的会话、配置与 provider 指向同一 agent" do
      previous_token = ENV["SEBAS_HTTP_TOKEN"]?
      ENV["SEBAS_HTTP_TOKEN"] = "m117-token"
      dir = M117Acc.tmp_dir("e10")
      M117Acc.write_fork_workflow(dir, "m117-e10-hook", agent: "scribe", webhook: true)
      M117Acc.write_fork_workflow(dir, "m117-e10-cron", agent: "scribe")
      config = M117Acc.config(1, scribe_min_tokens: 1)
      main_provider = M117Provider.new("fake/main")
      main_provider.summary = "main 摘要"
      scribe_provider = M117Provider.new("fake/scribe")
      scribe_provider.summary = "scribe 摘要"
      providers = {"fake/main" => main_provider, "fake/scribe" => scribe_provider}
      begin
        M117Acc.with_gateway(config, dir, providers) do |gateway|
          gateway.run
          base = "http://127.0.0.1:#{gateway.http.port}"
          response = HTTP::Client.post("#{base}/hooks/m117-e10-hook", headers: HTTP::Headers{
            "Authorization" => "Bearer m117-token",
          }, body: "{}")
          response.status_code.should eq(202)
          hook_session = "agent:scribe:hooks:webhook:m117-e10-hook"
          M117Acc.wait_sealed(gateway, hook_session, 1).should be_true
          hook_row = M117Acc.unwrap(gateway.lifecycle_store.get(hook_session))
          hook_row.agent_id.should eq("scribe")
          hook_row.kind.should eq("user")
          gateway.store.sealed_topic_segments(hook_session, 5).first.summary_text.should eq("scribe 摘要")
          Sessions::Compaction::Settings.resolve(config, hook_row.agent_id).enabled.should be_true
          Sessions::Compaction::LLMCompactor.agent_of(hook_session).should eq("scribe")

          wf = M117Acc.unwrap(gateway.engine.workflows["m117-e10-cron"]?)
          cron_run = M117Acc.unwrap(gateway.engine.start(wf, "evt-m117-e10-cron"))
          cron_session = "agent:scribe:engine:orchestration"
          M117Acc.wait_sealed(gateway, cron_session, 1).should be_true
          M117Acc.wait_done(gateway, cron_run).should be_true
          cron_row = M117Acc.unwrap(gateway.lifecycle_store.get(cron_session))
          cron_row.agent_id.should eq("scribe")
          gateway.store.sealed_topic_segments(cron_session, 5).first.summary_text.should eq("scribe 摘要")
          main_provider.compaction_requests.should be_empty
          scribe_provider.compaction_requests.size.should eq(2)
        end
      ensure
        if previous_token
          ENV["SEBAS_HTTP_TOKEN"] = previous_token
        else
          ENV.delete("SEBAS_HTTP_TOKEN")
        end
      end
    end

    it "E11 workflow 关闭开关不登记不封口；非 mapping/非布尔/未知键装载期被拒" do
      plain = Orchestration::DSL::Parser.parse_workflow(M117Acc.workflow_yaml("m117-e11-plain", M117Acc.empty_actions))
      Orchestration::RunEndCompaction.seal_enabled?(plain).should be_true
      off = Orchestration::DSL::Parser.parse_workflow(M117Acc.workflow_yaml("m117-e11-off", M117Acc.empty_actions,
        compaction: "false"))
      Orchestration::RunEndCompaction.seal_enabled?(off).should be_false

      expect_raises(Orchestration::DSL::DSLError, /workflow\.m117-e11-block\.compaction must be a mapping/) do
        Orchestration::DSL::Parser.parse_workflow(<<-YAML)
          id: m117-e11-block
          enabled: true
          trigger:
            type: cron
            schedule: "0 9 * * *"
          compaction: true
          actions:
            - id: a0
              tool: memory.save
              args: { key: k, body: b }
          YAML
      end
      expect_raises(Orchestration::DSL::DSLError, /workflow\.m117-e11-bad\.compaction\.seal_on_run_end must be a boolean/) do
        Orchestration::DSL::Parser.parse_workflow(M117Acc.workflow_yaml("m117-e11-bad", M117Acc.empty_actions,
          compaction: "\"no\""))
      end
      unknown = Orchestration::DSL::Parser.parse_workflow(<<-YAML)
        id: m117-e11-unknown
        enabled: true
        trigger:
          type: cron
          schedule: "0 9 * * *"
        compaction:
          seal_on_run_end: true
          extra: 1
        actions:
          - id: a0
            tool: memory.save
            args: { key: k, body: b }
        YAML
      Orchestration::DSL::Validator.validate(unknown, ["main"], ->(_c : String) { [] of String })
        .should eq(["workflow.m117-e11-unknown.compaction.extra: unknown key"])
      disabled = Orchestration::DSL::Parser.parse_workflow(<<-YAML)
        id: m117-e11-disabled
        enabled: false
        trigger:
          type: cron
          schedule: "0 9 * * *"
        compaction:
          extra: 1
        actions:
          - id: a0
            tool: memory.save
            args: { key: k, body: b }
        YAML
      Orchestration::DSL::Validator.validate(disabled, ["main"], ->(_c : String) { [] of String }).should be_empty

      dir = M117Acc.tmp_dir("e11")
      M117Acc.write_fork_workflow(dir, "m117-e11-off", compaction: "false")
      M117Acc.write_fork_workflow(dir, "m117-e11-on", compaction: "true")
      config = M117Acc.config(1)
      provider = M117Provider.new("fake/main")
      M117Acc.with_gateway(config, dir, provider) do |gateway|
        session = "agent:main:engine:orchestration"
        off_wf = M117Acc.unwrap(gateway.engine.workflows["m117-e11-off"]?)
        ::Log.capture("sebas.gateway", :info) do |logs|
          off_run = M117Acc.unwrap(gateway.engine.start(off_wf, "evt-m117-e11-off"))
          M117Acc.wait_done(gateway, off_run).should be_true
          sleep 30.milliseconds
          logs.check(:info, /run-end compaction evaluated run=run:m117-e11-off:evt-m117-e11-off .*result=not_applicable/)
        end
        gateway.lifecycle_store.get(session).should be_nil
        gateway.store.open_topic_segment(session).should be_nil
        gateway.store.sealed_topic_segments(session, 5).should be_empty
        provider.compaction_requests.should be_empty

        on_wf = M117Acc.unwrap(gateway.engine.workflows["m117-e11-on"]?)
        on_run = M117Acc.unwrap(gateway.engine.start(on_wf, "evt-m117-e11-on"))
        M117Acc.wait_sealed(gateway, session, 1).should be_true
        M117Acc.wait_done(gateway, on_run).should be_true
        gateway.lifecycle_store.get(session).should_not be_nil
        gateway.store.sealed_topic_segments(session, 5).size.should eq(1)
        provider.compaction_requests.size.should eq(1)
      end
    end

    it "E12 agent 级 compaction enabled=false 不登记不封口，其他 agent 不受影响" do
      dir = M117Acc.tmp_dir("e12")
      M117Acc.write_fork_workflow(dir, "m117-e12-scribe", agent: "scribe")
      M117Acc.write_fork_workflow(dir, "m117-e12-main", agent: "main")
      config = M117Acc.config(1, scribe_enabled: false, scribe_min_tokens: 1)
      provider = M117Provider.new("fake/main")
      M117Acc.with_gateway(config, dir, provider) do |gateway|
        scribe_wf = M117Acc.unwrap(gateway.engine.workflows["m117-e12-scribe"]?)
        scribe_run = M117Acc.unwrap(gateway.engine.start(scribe_wf, "evt-m117-e12-scribe"))
        M117Acc.wait_done(gateway, scribe_run).should be_true
        scribe_session = "agent:scribe:engine:orchestration"
        gateway.lifecycle_store.get(scribe_session).should be_nil
        gateway.store.open_topic_segment(scribe_session).should be_nil
        gateway.store.sealed_topic_segments(scribe_session, 5).should be_empty
        provider.compaction_requests.should be_empty

        main_wf = M117Acc.unwrap(gateway.engine.workflows["m117-e12-main"]?)
        main_run = M117Acc.unwrap(gateway.engine.start(main_wf, "evt-m117-e12-main"))
        main_session = "agent:main:engine:orchestration"
        M117Acc.wait_sealed(gateway, main_session, 1).should be_true
        M117Acc.wait_done(gateway, main_run).should be_true
        gateway.lifecycle_store.get(main_session).should_not be_nil
        gateway.store.sealed_topic_segments(main_session, 5).size.should eq(1)
      end
    end

    it "E13 显式传入对话会话键：不登记不封口，原 open 段保持" do
      dir = M117Acc.tmp_dir("e13")
      M117Acc.write_fork_workflow(dir, "m117-e13")
      config = M117Acc.config(1)
      provider = M117Provider.new("fake/main")
      M117Acc.with_gateway(config, dir, provider) do |gateway|
        convo = "agent:main:email:test-acc:peer@example.com"
        gateway.lifecycle_store.touch(convo, "main", "user")
        gateway.store.append_transcript(convo, "user", "existing conversation row")
        original_open = M117Acc.unwrap(gateway.store.open_topic_segment(convo))
        wf = M117Acc.unwrap(gateway.engine.workflows["m117-e13"]?)
        run_id = M117Acc.unwrap(gateway.engine.start(wf, "evt-m117-e13", ctx_session: convo))
        M117Acc.wait_terminal(gateway, run_id).should be_true
        gateway.store.task_status?(run_id).should eq("done")
        gateway.store.open_topic_segment(convo).try(&.segment_id).should eq(original_open.segment_id)
        gateway.store.sealed_topic_segments(convo, 5).should be_empty
        gateway.lifecycle_store.get(convo).try(&.status).should eq("active")
        gateway.lifecycle_store.get("agent:main:engine:orchestration").should be_nil
        provider.compaction_requests.should be_empty
      end
    end

    it "E14 原 run failed 与 runs.replay 各自封口一次；崩溃续跑同一 run 只封一次" do
      dir = M117Acc.tmp_dir("e14")
      M117Acc.write_failing_workflow(dir, "m117-e14")
      config = M117Acc.config(1)
      provider = M117Provider.new("fake/main")
      provider.summary = "M117 E14 摘要"
      M117Acc.with_gateway(config, dir, provider) do |gateway|
        wf = M117Acc.unwrap(gateway.engine.workflows["m117-e14"]?)
        session = "agent:main:engine:orchestration"
        orig = M117Acc.unwrap(gateway.engine.start(wf, "evt-m117-e14"))
        M117Acc.wait_terminal(gateway, orig).should be_true
        gateway.store.task_status?(orig).should eq("failed")
        M117Acc.wait_sealed(gateway, session, 1).should be_true
        provider.compaction_requests.size.should eq(1)

        replay = M117Acc.unwrap(gateway.ipc.commands.call("runs.replay", {
          "run_id"   => JSON::Any.new(orig),
          "operator" => JSON::Any.new("m117-acceptance"),
        }))
        replay.status.should eq(200)
        replay_run_id = M117Acc.unwrap(replay.payload)["run_id"].as_s
        M117Acc.wait_terminal(gateway, replay_run_id).should be_true
        gateway.store.task_status?(replay_run_id).should eq("failed")
        M117Acc.wait_sealed(gateway, session, 2).should be_true
        sealed = gateway.store.sealed_topic_segments(session, 10).sort_by(&.seq)
        sealed.size.should eq(2)
        sealed.map(&.summary_text).should eq(["M117 E14 摘要", "M117 E14 摘要"])
        sealed[1].first_transcript_id.should eq(sealed[0].last_transcript_id + 1)
        provider.compaction_requests.size.should eq(2)
      end

      tool = M117AppendTool.new
      compactor = M117FixedCompactor.new
      outcomes = [] of String
      store, lifecycle, engine, dir2 = M117Acc.direct_env("e14-resume", tool)
      begin
        M117Acc.with_config_yaml(<<-YAML) do
          agents:
            main:
              model: fake/main
              compaction:
                idle: { min_tokens: 1 }
                token: { enabled: false }
          YAML
          M117Acc.wire_terminal_seal(engine, store, lifecycle, compactor, outcomes)
          wf = M117Acc.direct_workflow("m117-e14-resume")
          engine.register(wf)
          run_id = "run:m117-e14-resume:evt-resume"
          store.record_intent(run_id, "workflow_run", "m117-e14-resume")
          store.finish_intent(run_id, "dispatched")
          store.create_task(run_id, "run",
            payload: %({"workflow":"m117-e14-resume","session":"agent:main:engine:orchestration"}))
          engine.resume_interrupted.should eq(1)
          wait_for(10.seconds) { store.task_status?(run_id) == "done" }.should be_true
          wait_for(10.seconds) { outcomes.size == 1 }.should be_true
          outcomes.should eq(["sealed"])
          tool.calls.should eq(1)
          store.sealed_topic_segments("agent:main:engine:orchestration", 5).size.should eq(1)
          engine.resume_interrupted.should eq(0)
          sleep 30.milliseconds
          store.sealed_topic_segments("agent:main:engine:orchestration", 5).size.should eq(1)
          compactor.calls.should eq(1)
        end
      ensure
        store.close
        FileUtils.rm_rf(dir2)
      end
    end

    it "E18 文档同步：§5 清单各项落地" do
      root = Path[__DIR__, "..", ".."]
      spec06 = File.read(root / "docs/design/spec/06-session-memory.md")
      spec06.should contain("无人值守 run 登记与终态封口")
      spec06.should contain("seal_on_run_end")
      spec06.should contain("空段")
      spec06.should contain("min_tokens")
      spec06.should contain("sessions.list")
      spec07 = File.read(root / "docs/design/spec/07-orchestration.md")
      spec07.should contain("run 会话登记与终态封口")
      spec07.should contain("seal_on_run_end")
      spec13 = File.read(root / "docs/design/spec/13-module-layout.md")
      spec13.should contain("run_terminal_sealer.cr")
      spec13.should contain("gateway_hooks.cr")
      topic = File.read(root / "docs/design/proposals/topic-segment-compaction.md")
      topic.should contain("run 终态")
      report = File.read(root / "docs/design/proposals/workflow-report-channel.md")
      report.should contain("run 终态封口")
      token = File.read(root / "docs/design/proposals/compaction-token-trigger.md")
      token.should contain("run 终态")
      token.should contain("小段阈值")
      contract = File.read(root / "docs/design/proposals/compaction-run-terminal-seal.md")
      contract.should contain("## 11.")
      contract.should contain("M11.7-WP4 #1214")
      readme = File.read(root / "docs/design/README.md")
      readme.should contain("compaction-run-terminal-seal.md")
      readme.should contain("#1214")
      changelog = File.read(root / "CHANGELOG.md")
      changelog.should contain("M11.7-WP4 #1214")
      changelog.should contain("seal_on_run_end")
      changelog.should contain("sessions.list")
    end
  end
end
