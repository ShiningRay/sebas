require "spec"
require "file_utils"
require "../../src/platform/store/store"
require "../../src/orchestration/scheduler/persistent_scheduler"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层）
def orch_sched_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-orch-sched-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def wake_schedule(id : String, kind : String, spec : String, policy : String = "coalesce",
                  tz : String? = nil, starts_at : String? = nil, enabled : Bool = true,
                  created_at : String = "2026-11-01T00:00:00Z") : ::Sebas::Platform::Store::WakeScheduleRow
  ::Sebas::Platform::Store::WakeScheduleRow.new(
    id: id, kind: kind, spec: spec, tz: tz, starts_at: starts_at, ends_at: nil,
    enabled: enabled, catch_up_policy: policy, created_at: created_at
  )
end

module Sebas
  describe "Orchestration::Scheduler (M5.1-WP3)" do
    # 验收①：两连接（模拟两进程）并发 claim 同一 occurrence 仅一胜
    it "atomic claim: exactly one of two concurrent claimers wins (验收①)" do
      store = orch_sched_store("claim-race")
      store.upsert_wake_schedule(wake_schedule("sched-a", "interval", "60"))
      t0 = ::Time.utc(2026, 12, 1, 9, 0, 0)
      ::Sebas::Orchestration::Scheduler.expand(store, store.wake_schedule("sched-a") || raise("spec 前置缺失"), t0)
      occ = store.due_occurrences(t0.to_rfc3339).first
      # 第二个独立连接 = 另一进程视角（WAL 下同库双写者）
      dir = store.path.parent
      store2 = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      now = t0 + 1.seconds
      # 交错认领：两连接先后对同一行 claim，恰好一胜（SQLite 写串行化背书）
      winner_a = store.claim_occurrence(occ.id, "worker-a", 60.seconds, now)
      winner_b = store2.claim_occurrence(occ.id, "worker-b", 60.seconds, now)
      (winner_a && !winner_b || !winner_a && winner_b).should be_true
      claimed = store.occurrence(occ.id) || raise("spec 前置缺失")
      claimed.state.should eq("claimed")
      # 租约过期回收：过期 claimed 行可被另一 worker 接管（F 口径）
      reclaimed = store2.claim_occurrence(occ.id, "worker-b", 60.seconds, now + 61.seconds)
      reclaimed.should be_true
      (store2.occurrence(occ.id) || raise("spec 前置缺失")).claimed_by.should eq("worker-b")
      store.close
      store2.close
    end

    # 验收②：停机 3 天后重启，pending 不丢且按策略补跑可指认
    it "survives downtime: pending kept and catch-up policies distinguishable (验收②)" do
      store = orch_sched_store("downtime")
      t0 = ::Time.utc(2026, 12, 1, 0, 0, 0)
      # 三条同表达式的 hourly schedule，仅策略不同
      store.upsert_wake_schedule(wake_schedule("sched-skip", "cron", "0 * * * *", policy: "skip",
        created_at: t0.to_rfc3339))
      store.upsert_wake_schedule(wake_schedule("sched-coalesce", "cron", "0 * * * *", policy: "coalesce",
        created_at: t0.to_rfc3339))
      store.upsert_wake_schedule(wake_schedule("sched-catchup", "cron", "0 * * * *", policy: "catch_up",
        created_at: t0.to_rfc3339))
      # 停机前最后一轮展开（生成停机前欠账 + 未来 2 分钟前瞻）
      ::Sebas::Orchestration::Scheduler.expand_all(store, t0)
      store.close
      # 「重启」：新连接 + 时钟拨到 3 天后（模拟停机 72h 后的第一次扫描）
      store2 = ::Sebas::Platform::Store::Store.new(Path[Dir.tempdir, "sebas-orch-sched-spec", "downtime", "sebas.db"])
      t3 = t0 + 3.days
      ::Sebas::Orchestration::Scheduler.expand_all(store2, t3)
      now_rfc = t3.to_rfc3339
      # skip：错过簇收敛为一条 skipped 标记（不唤醒）
      skip_rows = store2.due_occurrences_for_schedule("sched-skip", now_rfc)
      skip_rows.should be_empty # skipped 不进 pending 候选
      # coalesce：错过簇收敛为一条 pending 代表行（认领时一次唤醒）
      coalesce_rows = store2.due_occurrences_for_schedule("sched-coalesce", now_rfc)
      coalesce_rows.size.should eq(1)
      # catch_up：逐条重放——72 个停机整点欠账全部在列，外加停机前沿用的
      # 首个整点行（created_at 锚：schedule 诞生于 t0，诞生前无实例）
      catchup_rows = store2.due_occurrences_for_schedule("sched-catchup", now_rfc)
      catchup_rows.size.should eq(73)
      # 三条 pending 代表行都可被认领触发（pending 不丢、按策略可指认）
      coalesce_rows.first.state.should eq("pending")
      catchup_rows.first.state.should eq("pending")
      store2.close
    end

    # 验收③：clock 注入——重叠窗口重展开不漏不重（slot 稳定身份去重）
    it "clock-injected overlapping expansions neither miss nor duplicate (验收③)" do
      store = orch_sched_store("overlap")
      t0 = ::Time.utc(2026, 12, 1, 8, 0, 0)
      # once/interval 实例都落在展开前瞻窗（[t0, t0+2m]）内
      store.upsert_wake_schedule(wake_schedule("sched-once", "once", "2026-12-01T08:01:00Z",
        created_at: t0.to_rfc3339))
      store.upsert_wake_schedule(wake_schedule("sched-int", "interval", "3600",
        starts_at: "2026-12-01T08:00:30Z", created_at: t0.to_rfc3339))
      sched_once = store.wake_schedule("sched-once") || raise("spec 前置缺失")
      sched_int = store.wake_schedule("sched-int") || raise("spec 前置缺失")
      # 多轮重叠窗口展开（时钟逐秒推进，窗口 [lower, now+ahead] 反复覆盖同一实例）
      (0..5).each do |i|
        now_i = t0 + i.seconds
        ::Sebas::Orchestration::Scheduler.expand(store, sched_once, now_i)
        ::Sebas::Orchestration::Scheduler.expand(store, sched_int, now_i)
      end
      # once：恰一行；interval：窗内恰一个网格点（08:00:30）
      occ_all = store.due_occurrences((t0 + 2.minutes).to_rfc3339)
      occ_all.map(&.schedule_id).tally["sched-once"].should eq(1)
      occ_all.map(&.schedule_id).tally["sched-int"].should eq(1)
      # slot 稳定身份：重展开命中同一行（INSERT OR IGNORE 去重）
      occ = occ_all.find { |row| row.schedule_id == "sched-once" } || raise("spec 前置缺失")
      occ.slot.should eq("inst:2026-12-01T08:01:00Z")
      # 认领后 fire 计数恰一（不漏不重的消费面）
      fired = ::Sebas::Orchestration::Scheduler.fire_due(store, t0 + 2.minutes, "worker-x") { |_sched, _occ| }
      fired.should eq(2)
      # 已认领行不再进入 due 集合
      store.due_occurrences((t0 + 3.minutes).to_rfc3339).should be_empty
      store.close
    end

    it "coalesce merges due siblings into a single wake at claim time" do
      store = orch_sched_store("coalesce")
      t0 = ::Time.utc(2026, 12, 1, 0, 0, 0)
      store.upsert_wake_schedule(wake_schedule("sched-co", "cron", "0 * * * *", policy: "coalesce",
        created_at: "2026-11-01T00:00:00Z"))
      # 手工播种两条到期 pending（模拟不同来源的欠账行）
      [t0 - 2.hours, t0 - 1.hour].each do |due|
        slot = "inst:#{due.to_rfc3339}"
        store.insert_occurrence(::Sebas::Platform::Store::OccurrenceRow.new(
          id: "sched-co:#{slot}", schedule_id: "sched-co", slot: slot,
          due_at: due.to_rfc3339, state: "pending",
          original_wall: nil, original_tz: nil, source_wall: nil, source_tz: nil,
          resolves_slot: nil, claimed_by: nil, claim_expires_at: nil,
          generated_for: "seed", created_at: "2026-11-01T00:00:00Z"))
      end
      wakes = [] of String
      fired = ::Sebas::Orchestration::Scheduler.fire_due(store, t0, "worker-co") { |_sched, occ| wakes << occ.id }
      fired.should eq(1) # 一轮恰一次唤醒
      wakes.size.should eq(1)
      # 兄弟行被合并，不再进入后续轮次
      store.due_occurrences(t0.to_rfc3339).should be_empty
      store.due_occurrences_for_schedule("sched-co", t0.to_rfc3339).should be_empty
      store.close
    end

    it "records gap instances as invalid rows with recoverable identity (§4.5 缺口实例)" do
      store = orch_sched_store("gap")
      # 纽约春季缺口 2026-03-08 02:30（本地时刻不存在）
      store.upsert_wake_schedule(wake_schedule("sched-gap", "once", "wall:2026-03-08T02:30:00",
        tz: "America/New_York", created_at: "2026-01-01T00:00:00Z"))
      ::Sebas::Orchestration::Scheduler.expand(store, store.wake_schedule("sched-gap") || raise("spec 前置缺失"), ::Time.utc(2026, 3, 1, 0, 0, 0))
      sched_id = "sched-gap"
      # 缺口行：invalid、due_at 空、恢复信息齐备、slot=gap:<wall>@<tz>
      store.due_occurrences(::Time.utc(2026, 3, 9).to_rfc3339).size.should eq(0) # invalid 不进唤醒
      row = store.occurrence("#{sched_id}:gap:2026-03-08T02:30:00@America/New_York")
      row.should_not be_nil
      gap_row = row || raise("spec 前置缺失")
      gap_row.state.should eq("invalid")
      gap_row.due_at.should be_nil
      gap_row.original_wall.should eq("2026-03-08T02:30:00")
      gap_row.original_tz.should eq("America/New_York")
      # 重展开幂等：同缺口不重复建行
      ::Sebas::Orchestration::Scheduler.expand(store, store.wake_schedule(sched_id) || raise("spec 前置缺失"), ::Time.utc(2026, 3, 2, 0, 0, 0))
      store.close
    end

    it "ambiguity resolves to the earlier UTC candidate (§2 口径②)" do
      store = orch_sched_store("ambiguous")
      # 纽约秋季重复 2026-11-01 01:30（EDT −04:00 早于 EST −05:00）
      store.upsert_wake_schedule(wake_schedule("sched-amb", "once", "wall:2026-11-01T01:30:00",
        tz: "America/New_York", created_at: "2026-10-01T00:00:00Z"))
      ::Sebas::Orchestration::Scheduler.expand(store, store.wake_schedule("sched-amb") || raise("spec 前置缺失"), ::Time.utc(2026, 10, 15, 0, 0, 0))
      row = store.occurrence("sched-amb:inst:2026-11-01T05:30:00Z") # EDT 候选 = UTC 较早者
      row.should_not be_nil
      store.close
    end

    # 回归（#67 目录跑实测）：半分钟处登记的每分钟 cron——走窗自 lower 所在
    # 分钟边界起步且行过滤下界同源；此前「边界行撞 instant < lower 被拒却已
    # 消耗错过簇配额」会永久丢失所有实例
    it "fires the boundary minute for a mid-minute registration (整分边界回归)" do
      store = orch_sched_store("boundary")
      t0 = ::Time.utc(2026, 12, 1, 9, 0, 30)
      store.upsert_wake_schedule(wake_schedule("sched-b", "cron", "* * * * *",
        created_at: t0.to_rfc3339))
      schedule = store.wake_schedule("sched-b") || raise("spec 前置缺失")
      ::Sebas::Orchestration::Scheduler.expand(store, schedule, t0 + 5.seconds)
      rows = store.due_occurrences((t0 + 6.seconds).to_rfc3339)
      rows.size.should eq(1)
      (rows[0] || raise("spec 前置缺失")).slot.should eq("inst:2026-12-01T09:00:00Z")
      store.close
    end

    # 回归（#348 review ①）：keeper 认领失败即整体回滚，兄弟行不动——
    # 非原子的「先合并后认领」会把新插入的到期行合并进认领失败的 keeper
    it "claim_and_merge rolls back sibling merge when the keeper claim fails" do
      store = orch_sched_store("claim-merge")
      t0 = ::Time.utc(2026, 12, 1, 9, 0, 0)
      store.upsert_wake_schedule(wake_schedule("sched-cm", "cron", "0 * * * *", created_at: t0.to_rfc3339))
      ::Sebas::Orchestration::Scheduler.expand(store, store.wake_schedule("sched-cm") || raise("spec 前置缺失"), t0)
      # 预先占住 keeper 槽位：直接认领（模拟另一协调者已持有）
      rows = store.due_occurrences(t0.to_rfc3339)
      keeper = rows[0] || raise("spec 前置缺失")
      store.claim_occurrence(keeper.id, "other-worker", 3600.seconds, t0)
      # keeper 认领必败：claim_and_merge 返回 false 且不产生 merged 行
      store.claim_and_merge("sched-cm", keeper.id, "worker-a", 60.seconds, t0 + 1.seconds,
        merge_siblings: true).should be_false
      store.due_occurrences(t0.to_rfc3339).should be_empty # 兄弟未被误合并（仍 pending——此处无其他行）
      store.close
    end

    # 回归（#348 review ②）：coalesce 簇进度锚 expanded_to——代表行被认领转
    # done 后，后续展开不得把同簇剩余欠账降级为逐条唤醒
    it "coalesce keeps one wake per downtime cluster across passes (进度锚独立于代表行)" do
      store = orch_sched_store("cluster-progress")
      t0 = ::Time.utc(2026, 12, 1, 0, 0, 0)
      store.upsert_wake_schedule(wake_schedule("sched-daily", "cron", "0 0 * * *",
        created_at: t0.to_rfc3339))
      schedule = store.wake_schedule("sched-daily") || raise("spec 前置缺失")
      # 停机 3 天后首轮展开：簇 72 个错过日 + 代表行
      t3 = t0 + 3.days
      ::Sebas::Orchestration::Scheduler.expand(store, schedule, t3)
      total_fired = 0
      # 三轮「扫描→消费→再展开」（消费即 done，模拟 TriggerManager 收口）；
      # 每轮重读 schedule 行——生产 expand_all 亦逐轮取新行（进度锚随读随用）
      3.times do |i|
        now_i = t3 + i.minutes
        schedule = store.wake_schedule("sched-daily") || raise("spec 前置缺失")
        ::Sebas::Orchestration::Scheduler.expand(store, schedule, now_i)
        ::Sebas::Orchestration::Scheduler.fire_due(store, now_i, "worker-x") do |_sched, occ|
          total_fired += 1
          store.transition_occurrence!(occ.id, "claimed", "done")
        end
      end
      total_fired.should eq(1) # 三天欠账合并唤醒恰一次，不逐日重放
      # 未来实例照常生成（不因进度锚前瞻被吞：+2 分钟窗内无整点，此处只验簇面）
      schedule_after = store.wake_schedule("sched-daily") || raise("spec 前置缺失")
      schedule_after.expanded_to.should_not be_nil
      store.close
    end

    # 回归（#348 review ④）：claim 后崩溃（租约过期）的行重新进入扫描并再次
    # 触发；消费收口 done 后不再重复
    it "recovers an expired claimed occurrence via the scan and retires it after receipt" do
      store = orch_sched_store("lease-recovery")
      t0 = ::Time.utc(2026, 12, 1, 9, 0, 0)
      store.upsert_wake_schedule(wake_schedule("sched-rec", "once", "2026-12-01T09:00:00Z",
        created_at: t0.to_rfc3339))
      schedule = store.wake_schedule("sched-rec") || raise("spec 前置缺失")
      ::Sebas::Orchestration::Scheduler.expand(store, schedule, t0)
      fired = 0
      # 第一轮：认领后「崩溃」（不收口 done，ttl 60s）
      ::Sebas::Orchestration::Scheduler.fire_due(store, t0 + 1.seconds, "worker-a", 60.seconds) do |_s, _o|
        fired += 1
      end
      fired.should eq(1)
      # 租约期内：不重复投递
      ::Sebas::Orchestration::Scheduler.fire_due(store, t0 + 30.seconds, "worker-b", 60.seconds) do |_s, _o|
        fired += 1
      end
      fired.should eq(1)
      # 租约过期（61s > 60s ttl）：恢复扫描重新触发（engine 侧 intent 幂等兜底重复执行）
      ::Sebas::Orchestration::Scheduler.fire_due(store, t0 + 62.seconds, "worker-b", 60.seconds) do |_s, occ|
        fired += 1
        store.transition_occurrence!(occ.id, "claimed", "done")
      end
      fired.should eq(2)
      # 收口后不再重投
      ::Sebas::Orchestration::Scheduler.fire_due(store, t0 + 120.seconds, "worker-b") do |_s, _o|
        fired += 1
      end
      fired.should eq(2)
      store.close
    end

    it "skips expansion for event/poll kinds and disabled schedules" do
      store = orch_sched_store("bounds")
      store.upsert_wake_schedule(wake_schedule("sched-event", "event", %({"source": "email.*"})))
      store.upsert_wake_schedule(wake_schedule("sched-off", "interval", "60", enabled: false))
      t0 = ::Time.utc(2026, 12, 1, 9, 0, 0)
      ::Sebas::Orchestration::Scheduler.expand_all(store, t0)
      store.due_occurrences(t0.to_rfc3339).should be_empty
      store.close
    end
  end
end
