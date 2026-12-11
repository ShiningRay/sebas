require "spec"
require "file_utils"
require "../../src/orchestration/approvals/approvals"
require "../../src/platform/store/store"

def approval_tmp_store
  dir = Path[Dir.tempdir, "sebas-approval-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

module Sebas
  describe "approval center (M2-WP4)" do
    after_each do
      # 恢复真实时钟，避免污染其他用例
      ::Sebas::Orchestration::Approvals.clock = -> { Time.utc }
    end

    it "denies on timeout with injected clock fast-forward (§14 M2 验收第 2 条)" do
      virtual = Time.utc(2026, 11, 19, 12, 0, 0)
      ::Sebas::Orchestration::Approvals.clock = -> { virtual }

      # 后台 fiber：1 秒（虚拟时钟快进 1 小时）后放行虚拟时钟
      spawn do
        sleep 1.seconds
        virtual_copy = virtual + 1.hours
        ::Sebas::Orchestration::Approvals.clock = -> { virtual_copy }
      end

      center = ::Sebas::Orchestration::Approvals::Center.new
      start = Time.instant
      decision = center.request("message.send", %({"peer": "x"}), "run:t1", false, "manual", timeout_seconds: 600)
      elapsed = Time.instant - start
      decision.approved.should be_false
      decision.reason.should contain("timeout deny")
      elapsed.should be < 3.seconds # 注入时钟快进：不等真实 600s
    end

    it "approves when the operator approves via dual entry API (人工放行)" do
      store = approval_tmp_store
      center = ::Sebas::Orchestration::Approvals::Center.new(store)
      done = Channel(::Sebas::Orchestration::Approvals::Decision).new
      spawn do
        done.send(center.request("memory.save", %({"key": "k"}), "run:t2", false, "manual"))
      end
      # 等待 pending 出现后人工批准
      deadline = Time.instant + 5.seconds
      approved_ok = false
      while Time.instant < deadline
        pending = center.pending_requests
        if pending.size == 1
          center.approve(pending.first.id, "boss")
          approved_ok = true
          break
        end
        sleep 50.milliseconds
      end
      approved_ok.should be_true
      decision = nil
      select
      when d = done.receive
        decision = d
      when timeout 5.seconds
        fail("no approval decision within 5s")
      end
      decision.approved.should be_true
      decision.reason.should contain("approved by boss")
      store.close
    end

    it "honors operator deny (人工拒绝)" do
      store = approval_tmp_store
      center = ::Sebas::Orchestration::Approvals::Center.new(store)
      done = Channel(::Sebas::Orchestration::Approvals::Decision).new
      spawn do
        done.send(center.request("message.send", %({"peer": "y"}), "run:t3", false, "manual"))
      end
      deadline = Time.instant + 5.seconds
      denied_ok = false
      while Time.instant < deadline
        pending = center.pending_requests
        if pending.size == 1
          center.deny(pending.first.id, "boss")
          denied_ok = true
          break
        end
        sleep 50.milliseconds
      end
      denied_ok.should be_true
      decision = nil
      select
      when d = done.receive
        decision = d
      when timeout 5.seconds
        fail("no deny decision within 5s")
      end
      decision.approved.should be_false
      decision.reason.should contain("denied by boss")
      store.close
    end

    it "denies unattended runs by default (无人值守 deny)" do
      center = ::Sebas::Orchestration::Approvals::Center.new
      decision = center.request("message.send", %({"peer": "z"}), "run:t4", true, "manual")
      decision.approved.should be_false
      decision.reason.should contain("unattended")
    end

    it "blocks hardline commands in every mode (hardline 不可 override)" do
      center = ::Sebas::Orchestration::Approvals::Center.new
      {"manual", "off"}.each do |mode|
        decision = center.request("command.run", %({"cmd": "rm -rf /"}), "run:t5", true, mode)
        decision.approved.should be_false
        decision.reason.should contain("hardline")
        attended = center.request("command.run", %({"cmd": "Format-Volume -DriveLetter C"}), "run:t6", false, mode)
        attended.approved.should be_false
        attended.reason.should contain("hardline")
      end
    end

    it "passes through mode=off but still blocks hardline (off 放行)" do
      center = ::Sebas::Orchestration::Approvals::Center.new
      decision = center.request("memory.save", %({"key": "k"}), "run:t7", false, "off")
      decision.approved.should be_true
      decision.reason.should eq("mode=off")
    end

    it "replays decisions from memo (§7.3 决策级幂等)" do
      store = approval_tmp_store
      center = ::Sebas::Orchestration::Approvals::Center.new(store)
      first = center.request("memory.save", %({"key": "memo"}), "run:t8", false, "manual", timeout_seconds: 1)
      # timeout deny（无人批准，1 秒后超时）
      first.approved.should be_false
      # 重放同一请求：memo 决策（timeout deny）直接返回，不再等待
      replay = center.request("memory.save", %({"key": "memo"}), "run:t8", false, "manual", timeout_seconds: 1)
      replay.approved.should be_false
      replay.reason.should contain("memo")
      store.close
    end

    # M6.5-WP2 #265：审批事件双向（requested / decided）。
    # 反向断言「锁内无 publish」：sink 里调用 pending_requests 会重入 @mutex；
    # Crystal 1.22 的 Mutex 是 checked Sync::Mutex，同 fiber 重入抛
    # `Sync::Error::Deadlock`（不是挂起死等），所以把 sink 挪进临界区时这里
    # 会以异常/超时失败而不是变绿。
    it "emits approval.requested/decided outside the mutex (#265)" do
      store = approval_tmp_store
      center = ::Sebas::Orchestration::Approvals::Center.new(store)
      seen = [] of {String, Hash(String, JSON::Any)}
      center.on_event = ->(kind : String, payload : Hash(String, JSON::Any)) do
        # 锁外证据：能同步取到 pending 快照（锁内重入会抛 Sync::Error::Deadlock）
        pending_ids = center.pending_requests.map(&.id)
        payload["pending_ids"] = JSON::Any.new(pending_ids.map { |id| JSON::Any.new(id) })
        seen << {kind, payload}
      end

      done = Channel(::Sebas::Orchestration::Approvals::Decision).new
      spawn do
        done.send(center.request("memory.save", %({"key": "evt"}), "run:evt", false, "manual"))
      end
      deadline = Time.instant + 5.seconds
      approved_ok = false
      while Time.instant < deadline
        pending = center.pending_requests
        if pending.size == 1
          center.approve(pending.first.id, "boss")
          approved_ok = true
          break
        end
        sleep 50.milliseconds
      end
      approved_ok.should be_true
      decision = nil.as(::Sebas::Orchestration::Approvals::Decision?)
      select
      when d = done.receive
        decision = d
      when timeout 5.seconds
        fail "approval did not return"
      end
      result = decision.should_not be_nil
      result.approved.should be_true

      kinds = seen.map(&.first)
      kinds.should eq(["approval.requested", "approval.decided"])

      requested = seen[0][1]
      requested["id"].as_s.should eq("approval:run:evt:memory.save:#{::Digest::SHA1.hexdigest(%({"key": "evt"}))}")
      requested["tool"].as_s.should eq("memory.save")
      requested["args"].as_s.should eq(%({"key": "evt"}))
      requested["run_id"].as_s.should eq("run:evt")
      requested["deadline"].as_s.should_not be_empty
      # requested 发出时该请求已在 pending 中（订阅方可直接对账）
      requested["pending_ids"].as_a.map(&.as_s).should contain("approval:run:evt:memory.save:#{::Digest::SHA1.hexdigest(%({"key": "evt"}))}")

      decided = seen[1][1]
      decided["approved"].as_bool.should be_true
      decided["reason"].as_s.should contain("approved by boss")
      decided["tool"].as_s.should eq("memory.save")
      decided["run_id"].as_s.should eq("run:evt")
      # decided 发出时 pending 已清空（与 approvals.pending 一致）
      decided["pending_ids"].as_a.should be_empty
      store.close
    end

    it "emits a decided event when a late approve is rejected as expired (#265)" do
      store = approval_tmp_store
      center = ::Sebas::Orchestration::Approvals::Center.new(store)
      seen = [] of String
      center.on_event = ->(kind : String, _payload : Hash(String, JSON::Any)) do
        seen << kind
      end
      virtual = Time.utc(2026, 12, 1, 0, 0, 0)
      ::Sebas::Orchestration::Approvals.clock = -> { virtual }

      done = Channel(::Sebas::Orchestration::Approvals::Decision).new
      spawn do
        done.send(center.request("memory.save", %({"key": "late"}), "run:late", false, "manual", timeout_seconds: 1))
      end
      deadline = Time.instant + 5.seconds
      pending_id = nil.as(String?)
      while Time.instant < deadline
        if (pending = center.pending_requests).size == 1
          pending_id = pending.first.id
          break
        end
        sleep 20.milliseconds
      end
      request_id = pending_id.should_not be_nil
      # 时钟越过 deadline 后再批准：决策被拒（不写 memo），但仍应发出 decided
      virtual = virtual + 2.seconds
      ::Sebas::Orchestration::Approvals.clock = -> { virtual }
      center.approve(request_id, "boss").should be_false
      seen.should contain("approval.requested")
      seen.should contain("approval.decided")
      store.close
    end

    # #515 review 应修 3：deadline 竞态下返回值得与 memo/事件一致。
    # 操作员在 deadline 前批准（decide 接受并已广播 approved=true），等待侧醒来时
    # 已过 deadline——旧实现直接 deny，导致 memo/事件说批准、request 返回拒绝。
    it "returns the accepted decision when approval lands just before the deadline (#265)" do
      store = approval_tmp_store
      center = ::Sebas::Orchestration::Approvals::Center.new(store)
      seen = [] of {String, Hash(String, JSON::Any)}
      center.on_event = ->(kind : String, payload : Hash(String, JSON::Any)) do
        seen << {kind, payload}
      end
      virtual = Time.utc(2026, 12, 1, 0, 0, 0)
      ::Sebas::Orchestration::Approvals.clock = -> { virtual }

      done = Channel(::Sebas::Orchestration::Approvals::Decision).new
      spawn do
        done.send(center.request("memory.save", %({"key": "race"}), "run:race", false, "manual", timeout_seconds: 1))
      end
      wait_deadline = Time.instant + 5.seconds
      request_id = nil.as(String?)
      while Time.instant < wait_deadline
        if (pending = center.pending_requests).size == 1
          request_id = pending.first.id
          break
        end
        sleep 20.milliseconds
      end
      id = request_id.should_not be_nil
      # 同一 fiber 内连续完成「批准 + 时钟越过 deadline」：等待侧下一次醒来时
      # 已过 deadline，必然走超时分支（approve 不 yield，故这里不存在观察窗口）
      center.approve(id, "boss").should be_true
      jump = virtual + 2.seconds
      ::Sebas::Orchestration::Approvals.clock = -> { jump }

      decision = nil.as(::Sebas::Orchestration::Approvals::Decision?)
      select
      when d = done.receive
        decision = d
      when timeout 5.seconds
        fail "approval did not return"
      end
      result = decision.should_not be_nil
      result.approved.should be_true
      result.reason.should contain("approved by boss")
      decided = seen.select { |kind, _| kind == "approval.decided" }
      decided.size.should eq(1)
      decided.first[1]["approved"].as_bool.should be_true
      store.close
    end

    # M8.4-WP3 #498 / 契约 §6.1：摘要展示不全 → 只允许拒绝。
    it "truncated args summary is deny-only: approve refused, deny accepted" do
      store = approval_tmp_store
      center = ::Sebas::Orchestration::Approvals::Center.new(store)
      long = "x" * (::Sebas::Orchestration::Approvals::DISPLAY_LIMIT + 1)
      done = Channel(::Sebas::Orchestration::Approvals::Decision).new
      spawn do
        done.send(center.request("command.exec", long, "run:trunc", false, "manual"))
      end

      request = wait_pending_request(center)
      request.deny_only.should be_true
      request.args_summary.size.should be > ::Sebas::Orchestration::Approvals::DISPLAY_LIMIT
      request.args_summary.should end_with(::Sebas::Orchestration::Approvals::TRUNCATION_MARKER)

      center.approve(request.id, "boss").should be_false
      # 拒绝批准后请求仍在 pending，可改走拒绝
      center.pending_requests.map(&.id).should contain request.id
      center.deny(request.id, "boss").should be_true

      decision = receive_decision(done)
      decision.approved.should be_false
      decision.reason.should contain("denied")
      store.close
    end

    it "approvable_ids skips deny-only requests (管理面收起批准入口的口径)" do
      plain = ::Sebas::Orchestration::Approvals::Request.new(
        "a", "memory.save", %({"k": 1}), "run:1", false, "manual", Time.utc, Time.utc)
      truncated = ::Sebas::Orchestration::Approvals::Request.new(
        "b", "command.exec", "y" * 600, "run:2", false, "manual", Time.utc, Time.utc,
        deny_only: true)
      ::Sebas::Orchestration::Approvals.approvable_ids([plain, truncated]).should eq Set{"a"}
    end
  end
end

private def wait_pending_request(center) : ::Sebas::Orchestration::Approvals::Request
  deadline = Time.instant + 5.seconds
  while Time.instant < deadline
    pending = center.pending_requests
    return pending.first if pending.size == 1
    sleep 20.milliseconds
  end
  raise "no pending approval appeared"
end

private def receive_decision(chan) : ::Sebas::Orchestration::Approvals::Decision
  select
  when d = chan.receive
    d
  when timeout 5.seconds
    raise "approval did not return"
  end
end
