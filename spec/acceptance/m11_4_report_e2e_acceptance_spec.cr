# frozen_string_literal: true

# spec-external-ok: 隔离实例验收，仅在临时目录、临时 SQLite 与本地回环运行，不访问外部服务
require "spec"
require "file_utils"
require "json"
require "../support/m11_4_acceptance_support"
require "../../src/orchestration/workflow_directory"
require "../../src/orchestration/reload/workflow_reloader"

module Sebas
  describe "M11.4 workflow 运行回执通道独立验收（#968，隔离实例）" do
    it "E1 无 report 块：解析/校验/执行/终态与账本零 report 变化" do
      raw = M114Acc.report_yaml("m114-e1")
      wf = Orchestration::DSL::Parser.parse_workflow(raw)
      wf.report.should be_nil
      calls = [] of String
      resolver = ->(channel : String) do
        calls << channel
        [] of String
      end
      Orchestration::DSL::Validator.validate(wf, ["main"], resolver).should be_empty
      calls.should be_empty

      tool = M114ScriptTool.new
      h = M114Acc.harness("e1", tool)
      begin
        wf2 = M114Acc.workflow("wf-m114-e1", report: false)
        h.engine.register(wf2)
        h.engine.run_sync(wf2, "evt-e1").ok?.should be_true
        M114Acc.unwrap(h.adapter).sends.should be_empty
        M114Acc.unwrap(h.adapter).attempts.should eq(0)
        h.store.task_status?("run:wf-m114-e1:evt-e1").should eq("done")
        h.store.ledger_replay("run:wf-m114-e1:evt-e1").map(&.kind).should eq(
          ["run.start", "action.start", "action.done", "run.done"])
      ensure
        M114Acc.close(h)
      end
    end

    it "E2 Engine 驱动 cron workflow：on 含 done 恰一封模板回执；缺省 on 时 done 不出站" do
      done_yaml = M114Acc.report_yaml("m114-e2-done", <<-BLOCK.strip)
        report:
          on: [done]
          channel: email
          account: test-acc
          peer: "ops@example.com"
          template: "wf=${workflow.id} status=${run.status} run=${run.id} evt=${trigger.event_id} src=${trigger.source}"
        BLOCK
      default_yaml = M114Acc.report_yaml("m114-e2-default", <<-BLOCK.strip)
        report:
          channel: email
          account: test-acc
          peer: "ops@example.com"
          template: "default ${run.status}"
        BLOCK
      M114Acc.with_gateway("e2", {"m114-e2-done" => done_yaml, "m114-e2-default" => default_yaml}) do |gateway, _dir|
        adapter = M114Adapter.new("email", "test-acc")
        gateway.channels.register(adapter)
        done_wf = M114Acc.unwrap(gateway.engine.workflows["m114-e2-done"]?)
        done_wf.report.try(&.on).should eq(["done"])
        run_id = M114Acc.unwrap(gateway.engine.start(done_wf, "evt-m114-e2"))
        M114Acc.wait_until { adapter.sends.size >= 1 }.should be_true
        M114Acc.wait_until { gateway.store.task_status?(run_id) == "done" }.should be_true
        adapter.sends.size.should eq(1)
        peer, content, adapter_key = adapter.sends.first
        peer.should eq("ops@example.com")
        content.should eq(
          "wf=m114-e2-done status=done run=#{run_id} evt=evt-m114-e2 src=")
        adapter_key.should eq("tool-send:report:evt-m114-e2:done")
        M114Acc.report_kinds(gateway.store, run_id).should eq(["report.requested", "report.sent"])
        requested = M114Acc.report_payload(gateway.store, run_id, "report.requested")
        requested["status"].as_s.should eq("done")
        requested["idempotency_key"].as_s.should eq("report:evt-m114-e2:done")

        default_wf = M114Acc.unwrap(gateway.engine.workflows["m114-e2-default"]?)
        default_wf.report.try(&.on).should eq(["failed", "stopped"])
        default_run = M114Acc.unwrap(gateway.engine.start(default_wf, "evt-m114-e2-default"))
        M114Acc.wait_until { gateway.store.task_status?(default_run) == "done" }.should be_true
        sleep 50.milliseconds
        adapter.sends.size.should eq(1)
        M114Acc.report_kinds(gateway.store, default_run).should be_empty
      end
    end

    it "E3 无活动恢复记录的 failed 立即回执；on 不含 failed 不出站" do
      cases = [
        {"permanent", M114ScriptTool.new(fail_times: -1, category: Tools::ErrorCategory::Permanent), nil, true},
        {"recovery-disabled", M114ScriptTool.new(fail_times: -1, category: Tools::ErrorCategory::Transient),
         Orchestration::DSL::RecoveryPolicy.new(false, 3), true},
        {"unclassified", M114ScriptTool.new(fail_times: -1, category: nil), nil, true},
        {"no-recovery-wiring", M114ScriptTool.new(fail_times: -1, category: Tools::ErrorCategory::Transient), nil, false},
      ]
      cases.each do |label, tool, recovery, with_recovery|
        h = M114Acc.harness("e3-#{label}", tool, with_recovery: with_recovery)
        begin
          wf = M114Acc.workflow("wf-m114-e3-#{label}", tool_name: "m114.action",
            on: ["failed"], template: "status=${run.status} action=${run.failed_action} error=${run.error}",
            recovery: recovery)
          h.engine.register(wf)
          run_id = "run:#{wf.id}:evt-e3-#{label}"
          h.engine.run_sync(wf, "evt-e3-#{label}").ok?.should be_false
          h.store.task_status?(run_id).should eq("failed")
          h.store.run_recoveries(false).should be_empty
          adapter = M114Acc.unwrap(h.adapter)
          adapter.sends.size.should eq(1)
          adapter.sends.first[1].should eq("status=failed action=a0 error=m114 failure")
          adapter.sends.first[2].should eq("tool-send:report:evt-e3-#{label}:failed")
          M114Acc.report_kinds(h.store, run_id).should eq(["report.requested", "report.sent"])
        ensure
          M114Acc.close(h)
        end
      end

      filtered_tool = M114ScriptTool.new(fail_times: -1)
      filtered = M114Acc.harness("e3-filtered", filtered_tool)
      begin
        wf = M114Acc.workflow("wf-m114-e3-filtered", on: ["done"])
        filtered.engine.register(wf)
        filtered.engine.run_sync(wf, "evt-e3-filtered").ok?.should be_false
        filtered.store.task_status?("run:wf-m114-e3-filtered:evt-e3-filtered").should eq("failed")
        M114Acc.unwrap(filtered.adapter).sends.should be_empty
        M114Acc.report_kinds(filtered.store, "run:wf-m114-e3-filtered:evt-e3-filtered").should be_empty
      ensure
        M114Acc.close(filtered)
      end
    end

    it "E4 有活动恢复记录：failed 暂缓；Attempt done 收口恰一封 done，无 failed 回执" do
      tool = M114ScriptTool.new(fail_times: 1, category: Tools::ErrorCategory::Transient)
      h = M114Acc.harness("e4", tool)
      begin
        wf = M114Acc.workflow("wf-m114-e4", on: ["done", "failed"],
          template: "status=${run.status} action=${run.failed_action} error=${run.error} run=${run.id}")
        h.engine.register(wf)
        orig = "run:wf-m114-e4:evt-e4"
        h.engine.run_sync(wf, "evt-e4").ok?.should be_false
        h.store.task_status?(orig).should eq("failed")
        rid = M114Acc.unwrap(h.store.run_recoveries(false).first?).id
        h.store.run_recovery(rid).try(&.state).should eq("retry_wait")
        adapter = M114Acc.unwrap(h.adapter)
        adapter.sends.should be_empty
        M114Acc.report_kinds(h.store, orig).should be_empty

        h.box.now = M114_T0 + 31.seconds
        M114Acc.unwrap(h.dispatcher).dispatch_due.should eq(1)
        attempt = "#{orig}:replay:1"
        M114Acc.wait_terminal(h.store, attempt).should be_true
        h.store.task_status?(attempt).should eq("done")
        adapter.sends.should be_empty
        M114Acc.report_kinds(h.store, attempt).should be_empty

        h.box.now = M114_T0 + 2.minutes
        M114Acc.unwrap(h.dispatcher).dispatch_due.should eq(1)
        adapter.sends.size.should eq(1)
        adapter.sends.first[1].should eq("status=done action= error= run=#{attempt}")
        adapter.sends.first[2].should eq("tool-send:report:evt-e4:done")
        M114Acc.report_kinds(h.store, attempt).should eq(["report.requested", "report.sent"])
        M114Acc.report_kinds(h.store, orig).should be_empty
        h.store.run_recovery(rid).should be_nil
        h.store.run_recoveries(false).should be_empty

        h.box.now = M114_T0 + 10.minutes
        M114Acc.unwrap(h.dispatcher).dispatch_due.should eq(0)
        adapter.sends.size.should eq(1)
      ensure
        M114Acc.close(h)
      end
    end

    it "E5 needs_attention 无回执；skip 收口按失败事实恰一封 failed" do
      tool = M114ScriptTool.new(fail_times: -1, category: Tools::ErrorCategory::Transient)
      h = M114Acc.harness("e5-needs", tool)
      begin
        wf = M114Acc.workflow("wf-m114-e5", on: ["done", "failed", "stopped"],
          template: "status=${run.status} action=${run.failed_action} error=${run.error} run=${run.id}",
          recovery: Orchestration::DSL::RecoveryPolicy.new(true, 2))
        h.engine.register(wf)
        orig = "run:wf-m114-e5:evt-e5"
        h.engine.run_sync(wf, "evt-e5").ok?.should be_false
        rid = M114Acc.unwrap(h.store.run_recoveries(false).first?).id
        adapter = M114Acc.unwrap(h.adapter)
        adapter.sends.should be_empty

        h.box.now = M114_T0 + 31.seconds
        M114Acc.unwrap(h.dispatcher).dispatch_due.should eq(1)
        attempt = "#{orig}:replay:1"
        M114Acc.wait_terminal(h.store, attempt).should be_true
        M114Acc.wait_until { h.store.run_recovery(rid).try(&.payload.attempts) == 2 }.should be_true
        adapter.sends.should be_empty

        h.box.now = M114_T0 + 62.seconds
        M114Acc.unwrap(h.dispatcher).dispatch_due.should eq(1)
        M114Acc.unwrap(h.store.run_recovery(rid)).state.should eq("needs_attention")
        adapter.sends.should be_empty
        M114Acc.unwrap(h.dispatcher).dispatch_due.should eq(0)
        adapter.sends.should be_empty

        writer = M114Acc.unwrap(h.writer)
        writer.skip(rid, "operator-1").ok?.should be_true
        h.store.run_recovery(rid).try(&.state).should eq("skipped")
        adapter.sends.size.should eq(1)
        failed_result = M114Acc.unwrap(h.store.task_result(attempt))
        adapter.sends.first[1].should eq(
          "status=failed action=a0 error=#{failed_result} run=#{attempt}")
        adapter.sends.first[2].should eq("tool-send:report:evt-e5:failed")
        writer.skip(rid, "operator-1").status.should eq(409)
        adapter.sends.size.should eq(1)
      ensure
        M114Acc.close(h)
      end
    end

    it "E5 waiting_user 无回执；用户跳过收口后恰一封 failed" do
      tool = M114ScriptTool.new(fail_times: -1, category: Tools::ErrorCategory::NeedsUser,
        error_message: "need credentials")
      h = M114Acc.harness("e5-wait", tool)
      begin
        wf = M114Acc.workflow("wf-m114-e5-wu", on: ["failed"])
        h.engine.register(wf)
        orig = "run:wf-m114-e5-wu:evt-wu"
        h.engine.run_sync(wf, "evt-wu").ok?.should be_false
        rid = M114Acc.unwrap(h.store.run_recoveries(false).first?).id
        h.store.run_recovery(rid).try(&.state).should eq("waiting_user")
        adapter = M114Acc.unwrap(h.adapter)
        adapter.sends.should be_empty
        M114Acc.report_kinds(h.store, orig).should be_empty
        M114Acc.unwrap(h.dispatcher).dispatch_due.should eq(0)

        M114Acc.unwrap(h.writer).skip(rid, "operator-2").ok?.should be_true
        h.store.run_recovery(rid).try(&.state).should eq("skipped")
        adapter.sends.size.should eq(1)
        adapter.sends.first[1].should eq(
          "status=failed action=a0 error=#{M114Acc.unwrap(h.store.task_result(orig))} run=#{orig}")
        adapter.sends.first[2].should eq("tool-send:report:evt-wu:failed")
      ensure
        M114Acc.close(h)
      end
    end

    it "E5 谱系最近 Run 为 stopped 时取消收口报 stopped" do
      tool = M114ScriptTool.new(fail_times: -1, category: Tools::ErrorCategory::Transient)
      h = M114Acc.harness("e5-stop", tool)
      begin
        wf = M114Acc.workflow("wf-m114-e5-stop", on: ["failed", "stopped"],
          template: "status=${run.status} action=${run.failed_action} error=${run.error} run=${run.id}",
          recovery: Orchestration::DSL::RecoveryPolicy.new(true, 1))
        h.engine.register(wf)
        orig = "run:wf-m114-e5-stop:evt-stop"
        h.engine.run_sync(wf, "evt-stop").ok?.should be_false
        rid = M114Acc.unwrap(h.store.run_recoveries(false).first?).id
        h.store.run_recovery(rid).try(&.state).should eq("needs_attention")
        adapter = M114Acc.unwrap(h.adapter)
        adapter.sends.should be_empty

        stopped_attempt = "#{orig}:replay:1"
        h.store.create_task(stopped_attempt, "run", parent_id: orig,
          payload: %({"workflow":"wf-m114-e5-stop","session":"agent:main:engine:orchestration"}))
        h.store.stop_task(stopped_attempt, %({"cancelled":true}))
        M114Acc.unwrap(h.writer).cancel(rid, "operator-3").ok?.should be_true
        h.store.run_recovery(rid).try(&.state).should eq("superseded")
        adapter.sends.size.should eq(1)
        adapter.sends.first[1].should eq("status=stopped action= error= run=#{stopped_attempt}")
        adapter.sends.first[2].should eq("tool-send:report:evt-stop:stopped")
      ensure
        M114Acc.close(h)
      end
    end

    it "E6 无活动恢复记录的 /stop：Run stopped 后立即报 stopped" do
      tool = M114ScriptTool.new
      h = M114Acc.harness("e6", tool)
      begin
        wf = M114Acc.workflow("wf-m114-e6", on: ["stopped"],
          template: "status=${run.status} action=${run.failed_action} error=${run.error}")
        h.engine.register(wf)
        run_id = "run:wf-m114-e6:evt-stop"
        h.engine.cancellations.request(run_id).should be_true
        h.engine.run_sync(wf, "evt-stop").ok?.should be_false
        h.store.task_status?(run_id).should eq("stopped")
        h.store.run_recoveries(false).should be_empty
        adapter = M114Acc.unwrap(h.adapter)
        adapter.sends.size.should eq(1)
        adapter.sends.first[1].should eq("status=stopped action= error=")
        adapter.sends.first[2].should eq("tool-send:report:evt-stop:stopped")
        kinds = h.store.ledger_replay(run_id).map(&.kind)
        kinds.should contain("run.cancelled")
        kinds.should contain("report.requested")
        kinds.should contain("report.sent")
      ensure
        M114Acc.close(h)
      end
    end

    it "E7 同一事件同一状态不双发；不同状态各至多一封；requested-only 屏障不补发" do
      tool = M114ScriptTool.new
      h = M114Acc.harness("e7", tool)
      begin
        wf = M114Acc.workflow("wf-m114-e7", on: ["done", "failed", "stopped"], template: "${run.status}")
        h.engine.register(wf)
        adapter = M114Acc.unwrap(h.adapter)
        run_id = "run:wf-m114-e7:evt-idem"
        h.engine.run_sync(wf, "evt-idem").ok?.should be_true
        adapter.sends.size.should eq(1)
        adapter.sends.first[2].should eq("tool-send:report:evt-idem:done")

        delivery = M114Acc.unwrap(h.delivery)
        delivery.on_run_terminal(wf, run_id, "agent:main:engine:orchestration", "done")
        adapter.sends.size.should eq(1)
        M114Acc.report_kinds(h.store, run_id).should eq(["report.requested", "report.sent"])

        replay_id = "#{run_id}:replay:1"
        delivery.on_run_terminal(wf, replay_id, "agent:main:engine:orchestration", "done")
        adapter.sends.size.should eq(1)
        M114Acc.report_kinds(h.store, replay_id).should eq(["report.requested", "report.sent"])

        failed_id = "#{run_id}:replay:2"
        delivery.on_run_terminal(wf, failed_id, "agent:main:engine:orchestration", "failed", "a0", "boom")
        adapter.sends.size.should eq(2)
        adapter.sends.last[2].should eq("tool-send:report:evt-idem:failed")
        delivery.on_run_terminal(wf, failed_id, "agent:main:engine:orchestration", "failed", "a0", "boom")
        adapter.sends.size.should eq(2)

        barrier_id = "run:wf-m114-e7:evt-barrier"
        h.store.ledger_append(barrier_id, "report.requested", %({"status":"failed"}))
        delivery.on_run_terminal(wf, barrier_id, "agent:main:engine:orchestration", "failed", "a0", "boom")
        adapter.sends.size.should eq(2)
        M114Acc.report_kinds(h.store, barrier_id).should eq(["report.requested"])
      ensure
        M114Acc.close(h)
      end
    end

    it "E8 模板只替换七变量、未知占位保留、run.error 截断 500" do
      long_error = "E" * 600
      tool = M114ScriptTool.new(fail_times: -1, error_message: long_error,
        category: Tools::ErrorCategory::Permanent)
      h = M114Acc.harness("e8", tool)
      begin
        template = "wf=${workflow.id};run=${run.id};status=${run.status};action=${run.failed_action};" \
                   "error=${run.error};evt=${trigger.event_id};src=${trigger.source};unknown=${trigger.nope}"
        wf = M114Acc.workflow("wf-m114-e8", on: ["done", "failed"], template: template)
        h.engine.register(wf)
        adapter = M114Acc.unwrap(h.adapter)
        run_id = "run:wf-m114-e8:evt-long"
        h.engine.run_sync(wf, "evt-long").ok?.should be_false
        adapter.sends.size.should eq(1)
        expected = "wf=wf-m114-e8;run=#{run_id};status=failed;action=a0;" \
                   "error=#{"E" * 500};evt=evt-long;src=hooks/wf-m114-e8;unknown=${trigger.nope}"
        adapter.sends.first[1].should eq(expected)
        adapter.sends.first[1].should_not contain("E" * 501)
        M114Acc.report_kinds(h.store, run_id).should eq(["report.requested", "report.sent"])

        tool.fail_times = 0
        done_id = "run:wf-m114-e8:evt-done"
        h.engine.run_sync(wf, "evt-done").ok?.should be_true
        adapter.sends.size.should eq(2)
        adapter.sends.last[1].should eq(
          "wf=wf-m114-e8;run=#{done_id};status=done;action=;error=;evt=evt-done;" \
          "src=hooks/wf-m114-e8;unknown=${trigger.nope}")
      ensure
        M114Acc.close(h)
      end
    end

    it "E9 出站不可达、发送失败与 intent 未知态：report.failed 不改终态、不重试" do
      no_adapter_tool = M114ScriptTool.new(fail_times: -1)
      no_adapter = M114Acc.harness("e9-no-adapter", no_adapter_tool, with_adapter: false)
      begin
        wf = M114Acc.workflow("wf-m114-e9-na", on: ["failed"])
        no_adapter.engine.register(wf)
        run_id = "run:wf-m114-e9-na:evt-na"
        no_adapter.engine.run_sync(wf, "evt-na").ok?.should be_false
        no_adapter.store.task_status?(run_id).should eq("failed")
        no_adapter.store.run_recoveries(false).should be_empty
        M114Acc.report_kinds(no_adapter.store, run_id).should eq(["report.requested", "report.failed"])
        payload = M114Acc.report_payload(no_adapter.store, run_id, "report.failed")
        payload["error_code"].as_s.should eq("no_adapter")
        M114Acc.unwrap(no_adapter.delivery).on_run_terminal(
          wf, run_id, "agent:main:engine:orchestration", "failed", "a0", "m114 failure")
        M114Acc.report_kinds(no_adapter.store, run_id).should eq(["report.requested", "report.failed"])
      ensure
        M114Acc.close(no_adapter)
      end

      send_tool = M114ScriptTool.new(fail_times: -1)
      send_fail = M114Acc.harness("e9-send-fail", send_tool)
      begin
        M114Acc.unwrap(send_fail.adapter).fail_next = true
        wf = M114Acc.workflow("wf-m114-e9-sf", on: ["failed"])
        send_fail.engine.register(wf)
        run_id = "run:wf-m114-e9-sf:evt-sf"
        send_fail.engine.run_sync(wf, "evt-sf").ok?.should be_false
        send_fail.store.task_status?(run_id).should eq("failed")
        send_fail.store.run_recoveries(false).should be_empty
        adapter = M114Acc.unwrap(send_fail.adapter)
        adapter.attempts.should eq(1)
        adapter.sends.should be_empty
        M114Acc.report_kinds(send_fail.store, run_id).should eq(["report.requested", "report.failed"])
        M114Acc.report_payload(send_fail.store, run_id, "report.failed")["error_code"].as_s.should_not be_empty
        M114Acc.unwrap(send_fail.delivery).on_run_terminal(
          wf, run_id, "agent:main:engine:orchestration", "failed", "a0", "m114 failure")
        adapter.attempts.should eq(1)
      ensure
        M114Acc.close(send_fail)
      end

      intent_tool = M114ScriptTool.new(fail_times: -1)
      intent = M114Acc.harness("e9-intent", intent_tool)
      begin
        wf = M114Acc.workflow("wf-m114-e9-intent", on: ["failed"])
        intent.engine.register(wf)
        run_id = "run:wf-m114-e9-intent:evt-intent"
        intent.store.memo_put("tool-send:report:evt-intent:failed", "intent")
        intent.engine.run_sync(wf, "evt-intent").ok?.should be_false
        intent.store.task_status?(run_id).should eq("failed")
        adapter = M114Acc.unwrap(intent.adapter)
        adapter.attempts.should eq(0)
        M114Acc.report_kinds(intent.store, run_id).should eq(["report.requested", "report.failed"])
        M114Acc.report_payload(intent.store, run_id, "report.failed")["error_code"].as_s.should eq("interrupted")
      ensure
        M114Acc.close(intent)
      end
    end

    it "E9 hook deny 与 preflight 拒绝：report.failed，不发送、不改终态" do
      deny_tool = M114ScriptTool.new(fail_times: -1)
      deny = M114Acc.harness("e9-hook-deny", deny_tool)
      begin
        registry = deny.registry
        registry.find("message.send").as(Tools::MessageSendTool).hook_bus =
          M114Acc.hook_bus("message.sending", M114DenyDispatch.new)
        wf = M114Acc.workflow("wf-m114-e9-deny", on: ["failed"])
        deny.engine.register(wf)
        run_id = "run:wf-m114-e9-deny:evt-deny"
        deny.engine.run_sync(wf, "evt-deny").ok?.should be_false
        deny.store.task_status?(run_id).should eq("failed")
        adapter = M114Acc.unwrap(deny.adapter)
        adapter.attempts.should eq(0)
        adapter.sends.should be_empty
        M114Acc.report_kinds(deny.store, run_id).should eq(["report.requested", "report.failed"])
        M114Acc.report_payload(deny.store, run_id, "report.failed")["error_code"].as_s.should eq("interrupted")
      ensure
        M114Acc.close(deny)
      end

      channels = Channels::Registry.new
      registry = Tools::Registry.new
      preflight_tool = M114PreflightSendTool.new
      registry.register(preflight_tool)
      preflight = M114Acc.harness("e9-preflight", with_adapter: false, with_recovery: false,
        custom_registry: registry, custom_channels: channels)
      begin
        wf = M114Acc.workflow("wf-m114-e9-pre", on: ["done"], actions_count: 0)
        preflight.engine.register(wf)
        run_id = "run:wf-m114-e9-pre:evt-pre"
        preflight.engine.run_sync(wf, "evt-pre").ok?.should be_true
        preflight.store.task_status?(run_id).should eq("done")
        preflight_tool.calls.should eq(0)
        M114Acc.report_kinds(preflight.store, run_id).should eq(["report.requested", "report.failed"])
        M114Acc.report_payload(preflight.store, run_id, "report.failed")["error_code"].as_s.should eq("preflight_denied")
      ensure
        M114Acc.close(preflight)
      end
    end

    it "E10 装载期拒绝：解析/校验/classify 与 workflows.create/update/热重载同口径" do
      expect_raises(Orchestration::DSL::DSLError, /workflow\.m114-bad\.report must be a mapping/) do
        Orchestration::DSL::Parser.parse_workflow(M114Acc.report_yaml("m114-bad", "report: true"))
      end
      expect_raises(Orchestration::DSL::DSLError, /workflow\.m114-bad\.report\.extra: unknown key/) do
        Orchestration::DSL::Parser.parse_workflow(
          M114Acc.report_yaml("m114-bad", "report:\n  channel: email\n  extra: 1"))
      end
      ["cancelled", "interrupted", "expired", "unknown"].each do |status|
        expect_raises(Orchestration::DSL::DSLError, /workflow\.m114-bad\.report\.on: unsupported status '#{status}'/) do
          Orchestration::DSL::Parser.parse_workflow(
            M114Acc.report_yaml("m114-bad", "report:\n  on: [#{status}]\n  channel: email"))
        end
      end
      expect_raises(Orchestration::DSL::DSLError, /workflow\.m114-bad\.report\.on must not be empty/) do
        Orchestration::DSL::Parser.parse_workflow(M114Acc.report_yaml("m114-bad", "report:\n  on: []\n  channel: email"))
      end
      expect_raises(Orchestration::DSL::DSLError, /duplicate status 'failed'/) do
        Orchestration::DSL::Parser.parse_workflow(
          M114Acc.report_yaml("m114-bad", "report:\n  on: [failed, failed]\n  channel: email"))
      end

      accounts = ->(channel : String) { channel == "email" ? ["test-acc"] : [] of String }
      valid = Orchestration::DSL::Parser.parse_workflow(M114Acc.report_yaml("m114-val", <<-BLOCK.strip))
        report:
          channel: email
          account: test-acc
          peer: "ops@example.com"
          template: "hi"
        BLOCK
      Orchestration::DSL::Validator.validate(valid, ["main"], accounts).should be_empty
      {
        "report:\n  channel: sms\n  account: test-acc\n  peer: p\n  template: t"                   => "workflow.m114-val.report.channel: channel 'sms' is not configured",
        "report:\n  channel: email\n  account: ghost\n  peer: p\n  template: t"                    => "workflow.m114-val.report.account: account 'ghost' is not configured for channel 'email'",
        "report:\n  channel: email\n  account: test-acc\n  peer: \"  \"\n  template: t"            => "workflow.m114-val.report.peer: must not be empty",
        "report:\n  channel: email\n  account: test-acc\n  peer: p\n  template: \"\""              => "workflow.m114-val.report.template: must not be empty",
        "report:\n  channel: email\n  account: test-acc\n  peer: p\n  template: \"#{"a" * 4001}\"" => "workflow.m114-val.report.template: must be at most 4000 characters (got 4001)",
      }.each do |block, expected|
        wf = Orchestration::DSL::Parser.parse_workflow(M114Acc.report_yaml("m114-val", block))
        Orchestration::DSL::Validator.validate(wf, ["main"], accounts).should eq([expected])
      end

      valid_yaml = M114Acc.report_yaml("m114-doc-wf", <<-BLOCK.strip)
        report:
          on: [done, failed]
          channel: email
          account: test-acc
          peer: "ops@example.com"
          template: "hi"
        BLOCK
      M114Acc.with_gateway("e10-gw", {"m114-doc-wf" => valid_yaml}) do |gateway, dir|
        gateway.engine.workflows.has_key?("m114-doc-wf").should be_true
        bad_create = M114Acc.report_yaml("m114-bad-create", <<-BLOCK.strip)
          report:
            channel: email
            account: ghost
            peer: p
            template: t
          BLOCK
        created = M114Acc.unwrap(gateway.ipc.commands.call(
          "workflows.create", {"source" => JSON::Any.new(bad_create)})).as(Admin::Service::Result)
        created.status.should eq(400)
        created.error.to_s.should contain("workflow.m114-bad-create.report.account")
        File.exists?(dir / "workflows" / "m114-bad-create.yaml").should be_false
        gateway.engine.workflows.has_key?("m114-bad-create").should be_false

        before = File.read(dir / "workflows" / "m114-doc-wf.yaml")
        bad_update = M114Acc.report_yaml("m114-doc-wf", <<-BLOCK.strip)
          report:
            channel: email
            account: ghost
            peer: p
            template: t
          BLOCK
        updated = M114Acc.unwrap(gateway.ipc.commands.call(
          "workflows.update", {"id" => JSON::Any.new("m114-doc-wf"), "source" => JSON::Any.new(bad_update)}))
          .as(Admin::Service::Result)
        updated.status.should eq(400)
        updated.error.to_s.should contain("workflow.m114-doc-wf.report.account")
        File.read(dir / "workflows" / "m114-doc-wf.yaml").should eq(before)
        gateway.engine.workflows["m114-doc-wf"].report.try(&.account).should eq("test-acc")
      end

      reload_dir = M114Acc.tmp_dir("e10-reload")
      store = Platform::Store::Store.new(reload_dir / "sebas.db")
      begin
        FileUtils.mkdir_p(reload_dir / "workflows")
        good = M114Acc.report_yaml("m114-reload", <<-BLOCK.strip)
          report:
            channel: email
            account: test-acc
            peer: p
            template: t
          BLOCK
        File.write(reload_dir / "workflows" / "m114-reload.yaml", good)
        executor = Tools::Executor.new(Tools.default_registry(Channels::Registry.new), Channels::Registry.new)
        engine = Orchestration::Engine.new(store, executor)
        triggers = Orchestration::TriggerManager.new(engine, Platform::Bus::Bus.new(16))
        reloader = Orchestration::WorkflowReloader.new(engine, triggers, reload_dir / "workflows",
          -> { ["main"] }, ->(channel : String) { channel == "email" ? ["test-acc"] : [] of String })
        first = reloader.reload
        first.failed.should be_empty
        engine.workflows.has_key?("m114-reload").should be_true

        bad_same = M114Acc.report_yaml("m114-reload", <<-BLOCK.strip)
          report:
            channel: email
            account: ghost
            peer: p
            template: t
          BLOCK
        File.write(reload_dir / "workflows" / "m114-reload.yaml", bad_same)
        second = reloader.reload
        second.skipped.should contain("m114-reload")
        engine.workflows.has_key?("m114-reload").should be_true
        engine.workflows["m114-reload"].report.try(&.account).should eq("test-acc")

        bad_new = M114Acc.report_yaml("m114-reload-new", <<-BLOCK.strip)
          report:
            channel: email
            account: ghost
            peer: p
            template: t
          BLOCK
        File.write(reload_dir / "workflows" / "m114-reload-new.yaml", bad_new)
        third = reloader.reload
        third.skipped.should contain("m114-reload-new")
        engine.workflows.has_key?("m114-reload-new").should be_false
      ensure
        store.close
        FileUtils.rm_rf(reload_dir)
      end
    end

    it "E11 账本三事件齐全；载荷不含正文、目标地址与凭据" do
      template = "SECRET_BODY ${run.status}"
      peer = "secret-peer@example.com"
      tool = M114ScriptTool.new
      h = M114Acc.harness("e11", tool)
      begin
        wf = M114Acc.workflow("wf-m114-e11", on: ["done", "failed"], template: template, peer: peer)
        h.engine.register(wf)
        run_id = "run:wf-m114-e11:evt-ok"
        h.engine.run_sync(wf, "evt-ok").ok?.should be_true
        M114Acc.report_kinds(h.store, run_id).should eq(["report.requested", "report.sent"])
        requested = M114Acc.report_payload(h.store, run_id, "report.requested")
        sent = M114Acc.report_payload(h.store, run_id, "report.sent")
        requested.as_h.keys.sort!.should eq(["account", "channel", "idempotency_key", "status"])
        sent.as_h.keys.sort!.should eq(["account", "channel", "idempotency_key", "status"])
        [requested, sent].each do |payload|
          raw = payload.to_json
          raw.should_not contain("SECRET_BODY")
          raw.should_not contain("secret-peer")
          raw.should_not contain("password")
          raw.should_not contain("content")
          raw.should_not contain("peer")
        end
      ensure
        M114Acc.close(h)
      end

      fail_tool = M114ScriptTool.new(fail_times: -1)
      hf = M114Acc.harness("e11-fail", fail_tool)
      begin
        M114Acc.unwrap(hf.adapter).fail_next = true
        wf = M114Acc.workflow("wf-m114-e11-f", on: ["failed"], template: template, peer: peer)
        hf.engine.register(wf)
        run_id = "run:wf-m114-e11-f:evt-fail"
        hf.engine.run_sync(wf, "evt-fail").ok?.should be_false
        M114Acc.report_kinds(hf.store, run_id).should eq(["report.requested", "report.failed"])
        requested = M114Acc.report_payload(hf.store, run_id, "report.requested")
        failed = M114Acc.report_payload(hf.store, run_id, "report.failed")
        requested.as_h.keys.sort!.should eq(["account", "channel", "idempotency_key", "status"])
        failed.as_h.keys.sort!.should eq(["account", "channel", "error_code", "idempotency_key", "status"])
        [requested, failed].each do |payload|
          raw = payload.to_json
          raw.should_not contain("SECRET_BODY")
          raw.should_not contain("secret-peer")
          raw.should_not contain("password")
          raw.should_not contain("content")
          raw.should_not contain("peer")
        end
      ensure
        M114Acc.close(hf)
      end
    end

    it "E12 回执经 message.sending 可改写/拒绝，不经 L3 审批" do
      tool = M114ScriptTool.new
      h = M114Acc.harness("e12-rewrite", tool)
      begin
        send_tool = h.registry.find("message.send").as(Tools::MessageSendTool)
        send_tool.side_effect.should eq(Tools::SideEffect::NetWrite)
        send_tool.hook_bus = M114Acc.hook_bus("message.sending", M114RewriteDispatch.new("rewritten report"))
        wf = M114Acc.workflow("wf-m114-e12", on: ["done"], template: "original report")
        h.engine.register(wf)
        h.engine.run_sync(wf, "evt-e12").ok?.should be_true
        adapter = M114Acc.unwrap(h.adapter)
        adapter.sends.size.should eq(1)
        adapter.sends.first[1].should eq("rewritten report")
        M114Acc.report_kinds(h.store, "run:wf-m114-e12:evt-e12").should eq(["report.requested", "report.sent"])
      ensure
        M114Acc.close(h)
      end

      deny_tool = M114ScriptTool.new
      hd = M114Acc.harness("e12-deny", deny_tool)
      begin
        hd.registry.find("message.send").as(Tools::MessageSendTool).hook_bus =
          M114Acc.hook_bus("message.sending", M114DenyDispatch.new)
        wf = M114Acc.workflow("wf-m114-e12-deny", on: ["done"], template: "blocked report")
        hd.engine.register(wf)
        hd.engine.run_sync(wf, "evt-deny").ok?.should be_true
        adapter = M114Acc.unwrap(hd.adapter)
        adapter.attempts.should eq(0)
        adapter.sends.should be_empty
        M114Acc.report_kinds(hd.store, "run:wf-m114-e12-deny:evt-deny").should eq(
          ["report.requested", "report.failed"])
        M114Acc.report_payload(hd.store, "run:wf-m114-e12-deny:evt-deny", "report.failed")["error_code"].as_s
          .should eq("interrupted")
      ensure
        M114Acc.close(hd)
      end
    end

    it "对照组：手写 message.send 与 task.end hook 不回归" do
      tool = M114ScriptTool.new
      h = M114Acc.harness("control-manual", tool)
      begin
        rec = M114RecordingDispatch.new
        h.engine.hook_bus = M114Acc.hook_bus("task.end", rec)
        action = Orchestration::DSL::Action.new("send", "message.send",
          %({"channel":"email","account":"report-acc","peer":"manual@example.com","content":"manual send"}),
          "effectful", "manual:${trigger.event_id}", "", 300)
        wf = Orchestration::DSL::Workflow.new("wf-m114-manual", "m11.4 control", true,
          Orchestration::DSL::Trigger.new("webhook", "", "hooks/wf-m114-manual"),
          [action], nil)
        h.engine.register(wf)
        h.engine.run_sync(wf, "evt-manual").ok?.should be_true
        adapter = M114Acc.unwrap(h.adapter)
        adapter.sends.size.should eq(1)
        adapter.sends.first[1].should eq("manual send")
        adapter.sends.first[2].should eq("tool-send:manual:evt-manual")
        M114Acc.wait_until { rec.hooks_seen.includes?("task.end") }.should be_true
        kinds = h.store.ledger_replay("run:wf-m114-manual:evt-manual").map(&.kind)
        kinds.should contain("action.done")
        kinds.should contain("run.done")
        M114Acc.report_kinds(h.store, "run:wf-m114-manual:evt-manual").should be_empty
      ensure
        M114Acc.close(h)
      end
    end

    it "对照组：手工 runs.replay 与恢复同谱系，收口单报" do
      tool = M114ScriptTool.new(fail_times: 1, category: Tools::ErrorCategory::Transient)
      h = M114Acc.harness("control-replay", tool)
      begin
        wf = M114Acc.workflow("wf-m114-manual-replay", on: ["done", "failed"],
          template: "status=${run.status} run=${run.id}")
        h.engine.register(wf)
        orig = "run:wf-m114-manual-replay:evt-manual"
        h.engine.run_sync(wf, "evt-manual").ok?.should be_false
        rid = M114Acc.unwrap(h.store.run_recoveries(false).first?).id
        adapter = M114Acc.unwrap(h.adapter)
        adapter.sends.should be_empty

        writer = Admin::Service::RunReplayWriter.new(h.store, h.engine,
          ->(task_id : String, event : String, payload : String) do
            h.ledger.append(task_id, event, payload)
          end)
        writer.replay(orig, "operator").ok?.should be_true
        attempt = "#{orig}:replay:1"
        M114Acc.wait_terminal(h.store, attempt).should be_true
        h.store.task_status?(attempt).should eq("done")
        adapter.sends.should be_empty

        # 手工 replay 的 handoff due 用真实时钟写入，时钟盒推进到真实时间之后
        h.box.now = Time.utc + 2.minutes
        M114Acc.unwrap(h.dispatcher).dispatch_due.should eq(1)
        adapter.sends.size.should eq(1)
        adapter.sends.first[1].should eq("status=done run=#{attempt}")
        adapter.sends.first[2].should eq("tool-send:report:evt-manual:done")
        M114Acc.report_kinds(h.store, attempt).should eq(["report.requested", "report.sent"])
        h.store.run_recovery(rid).should be_nil
      ensure
        M114Acc.close(h)
      end
    end

    it "E13 文档同步：spec 07 字段表/说明/幂等键与示例可装载校验" do
      root = Path[__DIR__, "..", ".."]
      spec07 = File.read(root / "docs/design/spec/07-orchestration.md")
      spec07.should contain("| `report` | 否 |")
      spec07.should contain("**运行回执 `report` 与恢复时序")
      spec07.should contain("report:${trigger.event_id}:${status}")
      spec07.should contain("report.requested")
      spec07.should contain("report.sent")
      spec07.should contain("report.failed")
      %w[workflow.id run.id run.status run.failed_action run.error trigger.event_id trigger.source].each do |name|
        spec07.should contain("${#{name}}")
      end
      example_path = root / "examples/workflows/report-on-failure.yaml"
      File.exists?(example_path).should be_true
      example = Orchestration::DSL::Parser.parse_workflow(File.read(example_path))
      example.report.should_not be_nil
      example.report.try(&.on).should eq(["failed", "stopped"])
      accounts = ->(channel : String) { channel == "email" ? ["personal-mailbox"] : [] of String }
      Orchestration::DSL::Validator.validate(example, ["main"], accounts).should be_empty
    end
  end
end
