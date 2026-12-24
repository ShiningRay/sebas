# frozen_string_literal: true

# spec-external-ok: 隔离实例验收，仅在临时目录、临时 SQLite 与本地回环 HTTP 运行，不访问外部服务
require "spec"
require "file_utils"
require "json"
require "log/spec"
require "../support/m11_7_acceptance_support"

module Sebas
  describe "M11.7 无人值守 run 终态封口故障注入、并发与对照组验收（#1214）" do
    it "E15 压缩器失败不阻塞 run：段保持 open，账本与关闭开关对照一致" do
      dir = M117Acc.tmp_dir("e15-fail")
      M117Acc.write_fork_workflow(dir, "m117-e15-on")
      M117Acc.write_fork_workflow(dir, "m117-e15-off", compaction: "false")
      config = M117Acc.config(1)
      provider = M117Provider.new("fake/main")
      provider.fail_compaction = true
      M117Acc.with_gateway(config, dir, provider) do |gateway|
        wf_on = M117Acc.unwrap(gateway.engine.workflows["m117-e15-on"]?)
        wf_off = M117Acc.unwrap(gateway.engine.workflows["m117-e15-off"]?)
        session = "agent:main:engine:orchestration"
        on_run = "run:m117-e15-on:evt-m117-e15-on"
        ::Log.capture("sebas.gateway", :warn) do |logs|
          started = M117Acc.unwrap(gateway.engine.start(wf_on, "evt-m117-e15-on"))
          started.should eq(on_run)
          M117Acc.wait_terminal(gateway, started).should be_true
          wait_for(10.seconds) { provider.compaction_requests.size == 1 }.should be_true
          sleep 30.milliseconds
          logs.check(:warn, /run-end compaction evaluated run=run:m117-e15-on:evt-m117-e15-on .*result=failed/)
        end
        gateway.store.task_status?(on_run).should eq("done")
        gateway.store.sealed_topic_segments(session, 5).should be_empty
        open = M117Acc.unwrap(gateway.store.open_topic_segment(session))
        gateway.lifecycle_store.get(session).try(&.status).should eq("active")

        off_run = M117Acc.unwrap(gateway.engine.start(wf_off, "evt-m117-e15-off"))
        M117Acc.wait_done(gateway, off_run).should be_true
        M117Acc.ledger_kinds(gateway.store, on_run)
          .should eq(M117Acc.ledger_kinds(gateway.store, off_run))
        gateway.store.open_topic_segment(session).try(&.segment_id).should eq(open.segment_id)
        gateway.store.sealed_topic_segments(session, 5).should be_empty
      end
    end

    it "E15 压缩器失败不触发 session.compact.after，异常只 warn" do
      tool = M117AppendTool.new
      outcomes = [] of String
      hook_bus, rec = M117Acc.compact_hook_bus
      runner = Sessions::Compaction::CompactionRunner.new(hook_bus)
      store, lifecycle, engine, dir = M117Acc.direct_env("e15-hook", tool)
      begin
        M117Acc.with_config_yaml(<<-YAML) do
          agents:
            main:
              model: fake/main
              compaction:
                idle: { min_tokens: 1 }
                token: { enabled: false }
          YAML
          M117Acc.wire_terminal_seal(engine, store, lifecycle, M117FailingCompactor.new, outcomes, runner)
          wf = M117Acc.direct_workflow("m117-e15-hook")
          engine.register(wf)
          ::Log.capture("sebas.orchestration.engine", :warn) do |logs|
            run_id = M117Acc.unwrap(engine.start(wf, "evt-m117-e15-hook"))
            wait_for(10.seconds) { store.task_status?(run_id) == "done" }.should be_true
            M117Acc.wait_hooks(rec, 1)
            sleep 80.milliseconds
            logs.check(:warn, /run terminal seal hook failed/)
          end
          rec.hooks_seen.should eq(["session.compact.before"])
          store.sealed_topic_segments("agent:main:engine:orchestration", 5).should be_empty
          store.open_topic_segment("agent:main:engine:orchestration").should_not be_nil
          lifecycle.get("agent:main:engine:orchestration").try(&.status).should eq("active")
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E15 锚点竞态（SealConflict）：只留先到摘要，run 仍 done，不重复摘要" do
      dir = M117Acc.tmp_dir("e15-race")
      M117Acc.write_fork_workflow(dir, "m117-race")
      config = M117Acc.config(1)
      provider = M117Provider.new("fake/main")
      provider.summary = "后到摘要"
      M117Acc.with_gateway(config, dir, provider) do |gateway|
        session = "agent:main:engine:orchestration"
        provider.on_compaction = -> do
          anchor = M117Acc.unwrap(gateway.store.last_transcript_id(session))
          gateway.lifecycle_store.seal_segment(session, anchor,
            Platform::Store::TopicSegmentSummary.new("先到摘要", 9))
          nil
        end
        wf = M117Acc.unwrap(gateway.engine.workflows["m117-race"]?)
        ::Log.capture("sebas.gateway", :warn) do |logs|
          run_id = M117Acc.unwrap(gateway.engine.start(wf, "evt-m117-race"))
          M117Acc.wait_terminal(gateway, run_id).should be_true
          wait_for(10.seconds) { provider.compaction_requests.size == 1 }.should be_true
          sleep 50.milliseconds
          logs.check(:warn, /run-end compaction evaluated run=run:m117-race:evt-m117-race .*result=failed/)
        end
        gateway.store.task_status?("run:m117-race:evt-m117-race").should eq("done")
        sealed = gateway.store.sealed_topic_segments(session, 5)
        sealed.size.should eq(1)
        sealed.first.summary_text.should eq("先到摘要")
        gateway.store.open_topic_segment(session).should be_nil
        gateway.lifecycle_store.get(session).try(&.status).should eq("dormant")
      end
    end

    it "E15 终态前登记失败：只 warn，终态 no_open_segment，run 仍 done" do
      dir = M117Acc.tmp_dir("e15-reg")
      store = Platform::Store::Store.new(dir / "sebas.db")
      lifecycle = M117FailingLifecycle.new(store, dir)
      tool = M117AppendTool.new
      registry = Tools::Registry.new
      registry.register(tool)
      executor = Tools::Executor.new(registry, Channels::Registry.new)
      engine = Orchestration::Engine.new(store, executor, lifecycle: lifecycle)
      outcomes = [] of String
      begin
        M117Acc.with_config_yaml(<<-YAML) do
          agents:
            main:
              model: fake/main
              compaction:
                idle: { min_tokens: 1 }
                token: { enabled: false }
          YAML
          M117Acc.wire_terminal_seal(engine, store, lifecycle, M117FixedCompactor.new, outcomes)
          wf = M117Acc.direct_workflow("m117-e15-reg", action_count: 0)
          engine.register(wf)
          ::Log.capture("sebas.orchestration.engine", :warn) do |logs|
            run_id = M117Acc.unwrap(engine.start(wf, "evt-m117-e15-reg"))
            wait_for(10.seconds) { store.task_status?(run_id) == "done" }.should be_true
            wait_for(10.seconds) { outcomes.size == 1 }.should be_true
            logs.check(:warn, /run start session touch skipped/)
          end
          outcomes.should eq(["no_open_segment"])
          store.sealed_topic_segments("agent:main:engine:orchestration", 5).should be_empty
          store.open_topic_segment("agent:main:engine:orchestration").should be_nil
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E15 回执不受封口失败影响：failed run 的 report 事件与关闭开关对照一致" do
      dir = M117Acc.tmp_dir("e15-report")
      report = "  on: [failed]\n  channel: email\n  account: test-acc\n  peer: \"accept@example.com\"\n  template: \"run ${run.id} ${run.status}\"\n"
      M117Acc.write_failing_workflow(dir, "m117-e15-rep-on", report: report)
      M117Acc.write_failing_workflow(dir, "m117-e15-rep-off", compaction: "false", report: report)
      config = M117Acc.config(1)
      provider = M117Provider.new("fake/main")
      provider.fail_compaction = true
      M117Acc.with_gateway(config, dir, provider) do |gateway|
        wf_on = M117Acc.unwrap(gateway.engine.workflows["m117-e15-rep-on"]?)
        wf_off = M117Acc.unwrap(gateway.engine.workflows["m117-e15-rep-off"]?)
        on_run = M117Acc.unwrap(gateway.engine.start(wf_on, "evt-m117-e15-rep-on"))
        M117Acc.wait_terminal(gateway, on_run).should be_true
        wait_for(10.seconds) do
          kinds = M117Acc.ledger_kinds(gateway.store, on_run)
          kinds.includes?("report.requested") && (kinds.includes?("report.sent") || kinds.includes?("report.failed"))
        end.should be_true
        wait_for(10.seconds) { provider.compaction_requests.size == 1 }.should be_true
        sleep 30.milliseconds

        off_run = M117Acc.unwrap(gateway.engine.start(wf_off, "evt-m117-e15-rep-off"))
        M117Acc.wait_terminal(gateway, off_run).should be_true
        wait_for(10.seconds) do
          kinds = M117Acc.ledger_kinds(gateway.store, off_run)
          kinds.includes?("report.requested") && (kinds.includes?("report.sent") || kinds.includes?("report.failed"))
        end.should be_true

        gateway.store.task_status?(on_run).should eq("failed")
        gateway.store.task_status?(off_run).should eq("failed")
        gateway.store.task_result(on_run).should eq(gateway.store.task_result(off_run))
        M117Acc.ledger_kinds(gateway.store, on_run)
          .should eq(M117Acc.ledger_kinds(gateway.store, off_run))
        gateway.store.sealed_topic_segments("agent:main:engine:orchestration", 5).should be_empty
        gateway.store.open_topic_segment("agent:main:engine:orchestration").should_not be_nil
      end
    end

    it "E16 并发与晚到回写：先终态封口无空洞、晚到回写由下一次登记段覆盖" do
      tool = M117AppendTool.new
      compactor = M117FixedCompactor.new
      outcomes = [] of String
      store, lifecycle, engine, dir = M117Acc.direct_env("e16", tool)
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
          wf = M117Acc.direct_workflow("m117-e16")
          engine.register(wf)
          session = "agent:main:engine:orchestration"
          gate = Channel(Nil).new
          appended = Channel(Nil).new(4)
          tool.on_after_append = -> { appended.send(nil); nil }
          tool.gate = gate
          started = Time.instant
          run_a = M117Acc.unwrap(engine.start(wf, "evt-m117-e16-a"))
          run_b = M117Acc.unwrap(engine.start(wf, "evt-m117-e16-b"))
          select
          when appended.receive
          when timeout(5.seconds)
            fail "concurrent append A did not arrive"
          end
          select
          when appended.receive
          when timeout(5.seconds)
            fail "concurrent append B did not arrive"
          end
          gate.send(nil)
          gate.send(nil)
          wait_for(10.seconds) { store.task_status?(run_a) == "done" && store.task_status?(run_b) == "done" }.should be_true
          wait_for(10.seconds) { outcomes.size == 2 }.should be_true
          elapsed = (Time.instant - started).total_milliseconds.round(1)
          outcomes.sort.should eq(["no_open_segment", "sealed"])
          sealed = store.sealed_topic_segments(session, 10).sort_by(&.seq)
          sealed.size.should eq(1)
          sealed.first.summary_text.should eq("m117 终态摘要 2 条")
          rows = store.transcripts(session, sealed.first.first_transcript_id - 1)
            .select { |row| row.id <= sealed.first.last_transcript_id }
          rows.size.should eq(2)
          store.open_topic_segment(session).should be_nil
          lifecycle.get(session).try(&.status).should eq("dormant")

          # 终态之后（dormant、无 open 段）的晚到回写留在段外，下一次 run 登记开段按 id 区间覆盖。
          late = store.append_transcript(session, "system", "late write after terminal")
          store.open_topic_segment(session).should be_nil
          tool.on_after_append = nil
          tool.gate = nil
          tool.text = "run3 row"
          run_c = M117Acc.unwrap(engine.start(wf, "evt-m117-e16-c"))
          wait_for(10.seconds) { store.task_status?(run_c) == "done" }.should be_true
          wait_for(10.seconds) { outcomes.size == 3 }.should be_true
          sealed2 = store.sealed_topic_segments(session, 10).sort_by(&.seq)
          sealed2.size.should eq(2)
          sealed2[1].first_transcript_id.should eq(sealed2[0].last_transcript_id + 1)
          sealed2[1].first_transcript_id.should eq(late.id)
          rows2 = store.transcripts(session, sealed2[1].first_transcript_id - 1)
            .select { |row| row.id <= sealed2[1].last_transcript_id }
          rows2.map(&.content).should eq(["late write after terminal", "run3 row"])
          sealed2[1].summary_text.should eq("m117 终态摘要 2 条")
          store.open_topic_segment(session).should be_nil
          puts "M11.7-METRICS concurrent_runs=2 concurrent_ms=#{elapsed} sealed_segments=#{sealed2.size} rows=#{store.transcripts(session).size} late_write_covered=true"
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E17 对照组：闲置封口与无 fork 的 run 不产生 LLM 调用" do
      # 闲置封口路径回归：独立 store/lifecycle + 可拨时钟，不经过 run 终态钩子。
      dir = M117Acc.tmp_dir("e17-idle")
      store = Platform::Store::Store.new(dir / "sebas.db")
      lifecycle = Sessions::Lifecycle::Store.new(store, dir)
      compactor = M117FixedCompactor.new
      begin
        M117Acc.with_config_yaml(<<-YAML) do
          agents:
            main:
              model: fake/main
              compaction:
                idle: { min_tokens: 1, idle_after: 30m }
                token: { enabled: false }
          YAML
          key = "agent:main:email:test-acc:idle@example.com"
          lifecycle.touch(key, "main", "user")
          store.append_transcript(key, "user", "idle row")
          sealer = Sessions::Compaction::IdleSealer.new(
            store, lifecycle, Sessions::Compaction::CompactionRunner.new, compactor,
            clock: -> { Time.utc + 1.hour },
            config_provider: -> { Platform::Config::CURRENT.get })
          sealer.scan_once.should eq(1)
          compactor.calls.should eq(1)
          sealed = store.sealed_topic_segments(key, 5)
          sealed.size.should eq(1)
          sealed.first.summary_text.should eq("m117 终态摘要 1 条")
          store.open_topic_segment(key).should be_nil
          lifecycle.get(key).try(&.status).should eq("dormant")
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end

      # 无 fork 动作的 workflow 终态空段跳过，不产生 LLM 调用（E6/E17 同证）。
      dir2 = M117Acc.tmp_dir("e17-nofork")
      M117Acc.write_empty_workflow(dir2, "m117-e17-empty")
      provider = M117Provider.new("fake/main")
      M117Acc.with_gateway(M117Acc.config(1), dir2, provider) do |gateway|
        wf = M117Acc.unwrap(gateway.engine.workflows["m117-e17-empty"]?)
        run_id = M117Acc.unwrap(gateway.engine.start(wf, "evt-m117-e17-empty"))
        M117Acc.wait_done(gateway, run_id).should be_true
        provider.compaction_requests.should be_empty
        provider.other_requests.should eq(0)
        gateway.store.open_topic_segment("agent:main:engine:orchestration").should_not be_nil
        gateway.store.sealed_topic_segments("agent:main:engine:orchestration", 5).should be_empty
      end
    end

    it "终态摘要耗时与并发段碎片化实测（确定性桩，非真实 LLM）" do
      tool = M117AppendTool.new
      compactor = M117FixedCompactor.new
      outcomes = [] of String
      store, lifecycle, engine, dir = M117Acc.direct_env("metrics-seq", tool)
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
          wf = M117Acc.direct_workflow("m117-metrics-seq")
          engine.register(wf)
          session = "agent:main:engine:orchestration"
          per_run = [] of Float64
          total_start = Time.instant
          3.times do |i|
            tool.text = "seq row #{i + 1}"
            run_start = Time.instant
            run_id = M117Acc.unwrap(engine.start(wf, "evt-m117-metrics-#{i + 1}"))
            wait_for(10.seconds) { store.task_status?(run_id) == "done" }.should be_true
            wait_for(10.seconds) { outcomes.size == i + 1 }.should be_true
            per_run << (Time.instant - run_start).total_milliseconds.round(1)
          end
          total_ms = (Time.instant - total_start).total_milliseconds.round(1)
          sealed = store.sealed_topic_segments(session, 10).sort_by(&.seq)
          sealed.size.should eq(3)
          sealed.each_with_index do |seg, i|
            seg.first_transcript_id.should eq(i + 1)
            seg.last_transcript_id.should eq(i + 1)
          end
          puts "M11.7-METRICS sequential_runs=3 total_ms=#{total_ms} per_run_ms=#{per_run.join(",")} sealed_segments=#{sealed.size} rows=#{store.transcripts(session).size}"
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
