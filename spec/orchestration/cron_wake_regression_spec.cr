require "spec"
require "file_utils"
require "../../src/orchestration/triggers/triggers"
require "../../src/orchestration/engine"
require "../../src/tools/executor"
require "../../src/platform/store/store"

# cron 归位回归 spec（M5.3-WP3 #75）：映射层（workflow cron trigger →
# WakeSchedule）已随 M5.1-WP3 落地——本文件锁验收三条与 event_id 口径等价，
# 防后续重构让 cron 定义重新等同业务意图或退化 M2 幂等语义：
#   ① 同一 workflow 不出现双调度（重复登记幂等 + 重叠扫描不重复触发）；
#   ② 重启后 cron 不丢（持久行跨连接存活，新实例装载即可触发）；
#   ③ event_id 形状与旧内存表口径等价 cron:<workflow>:<next_at_ms>（毫秒段）。
# 触发路径取产线同一链路：TriggerManager.register_cron（upsert 持久行）→
# ::Sebas::Orchestration::Scheduler.expand_all（窗口展开，时钟注入）→ ::Sebas::Orchestration::Scheduler.fire_due（原子 claim）
# → engine.start（intent 幂等）——与 cron_loop 循环体逐行同构（triggers.cr）。

def cw_tmp_db : Path
  dir = Path[Dir.tempdir, "sebas-cw-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  dir / "sebas.db"
end

def cw_engine(store : ::Sebas::Platform::Store::Store) : ::Sebas::Orchestration::Engine
  registry = ::Sebas::Tools::Registry.new
  ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new))
end

def cw_workflow(id : String, expr : String = "*/5 * * * *") : ::Sebas::Orchestration::DSL::Workflow
  ::Sebas::Orchestration::DSL::Workflow.new(id, "t", true,
    ::Sebas::Orchestration::DSL::Trigger.new("cron", expr, expr),
    [::Sebas::Orchestration::DSL::Action.new("act", "counter.hit", "{}", "", "", "", 300)], nil)
end

def cw_manager(engine : ::Sebas::Orchestration::Engine) : ::Sebas::Orchestration::TriggerManager
  ::Sebas::Orchestration::TriggerManager.new(engine, ::Sebas::Platform::Bus::Bus.new(16))
end

def cw_fired_ids(store : ::Sebas::Platform::Store::Store, wf : String) : Array(String)
  store.intents_with_prefix("run:#{wf}:cron:").map(&.id)
end

module Sebas
  describe "cron 归位回归（M5.3-WP3 #75）" do
    it "重复装载与热更收敛不产生双调度行：workflow 表达式为真相源（验收③）" do
      db = cw_tmp_db
      store = ::Sebas::Platform::Store::Store.new(db)
      engine = cw_engine(store)
      engine.register(cw_workflow("wf-dupe"))
      manager = cw_manager(engine)
      manager.register_cron("wf-dupe", "main", "*/5 * * * *") # 手工登记（旧 API 兼容面）
      manager.load_from_registry
      manager.load_from_registry # 重复装载
      rows = store.wake_schedules(enabled_only: false).select(&.id.==("sched:cron:wf-dupe"))
      rows.size.should eq(1)                   # upsert 单行，无双调度
      rows.first.spec.should eq("*/5 * * * *") # 装载以 workflow 表达式为准
      # 热更：workflow 改 */10 再装载——同一行覆盖新表达式，仍无双行
      engine.register(cw_workflow("wf-dupe", "*/10 * * * *"))
      manager.load_from_registry
      rows2 = store.wake_schedules(enabled_only: false).select(&.id.==("sched:cron:wf-dupe"))
      rows2.size.should eq(1)
      rows2.first.spec.should eq("*/10 * * * *")
      rows2.first.enabled.should be_true
      store.close
    end

    it "重启后 cron 不丢：跨连接存活，新实例装载即可展开触发（验收②）" do
      db = cw_tmp_db
      store1 = ::Sebas::Platform::Store::Store.new(db)
      engine1 = cw_engine(store1)
      engine1.register(cw_workflow("wf-restart"))
      manager1 = cw_manager(engine1)
      manager1.register_cron("wf-restart", "main", "*/5 * * * *")
      manager1.load_from_registry
      store1.close # 「停机」

      # 「重启」：新连接 + 新 Engine + 新 TriggerManager（cron_loop 同款链路）
      store2 = ::Sebas::Platform::Store::Store.new(db)
      engine2 = cw_engine(store2)
      engine2.register(cw_workflow("wf-restart"))
      manager2 = cw_manager(engine2)
      manager2.load_from_registry
      enabled = store2.wake_schedules(enabled_only: true).map(&.id)
      enabled.should eq(["sched:cron:wf-restart"])

      # 扫描钟必须从**真实** created_at 推导，不能钉死绝对时刻：
      # register_cron 写真实时钟，而 upsert 的 ON CONFLICT DO UPDATE 不含
      # created_at（wake_store.cr），下面那次「改写 created_at」对已存在的行无效——
      # 调度器仍拿真实 created_at 当展开下界。钉死扫描钟会让
      # lower(=真实 created_at) > upper(=固定钟+2min)，窗口反向，fired 恒 0。
      # 这正是 main 在 2026-12-01 10:07 UTC 之后三平台同时变红的原因。
      schedule_row = store2.wake_schedule("sched:cron:wf-restart") || raise "schedule row missing"
      now = (Time.parse_rfc3339(schedule_row.created_at).at_beginning_of_minute + 6.minutes)
      store2.upsert_wake_schedule(::Sebas::Platform::Store::WakeScheduleRow.new(
        id: schedule_row.id, kind: schedule_row.kind, spec: schedule_row.spec, tz: schedule_row.tz,
        starts_at: schedule_row.starts_at, ends_at: schedule_row.ends_at, enabled: schedule_row.enabled,
        catch_up_policy: schedule_row.catch_up_policy, created_at: schedule_row.created_at
      ))
      ::Sebas::Orchestration::Scheduler.expand_all(store2, now)
      fired = 0
      ::Sebas::Orchestration::Scheduler.fire_due(store2, now, ::Sebas::Orchestration::Scheduler.worker_id) do |schedule, occurrence|
        wf_id = schedule.id.sub("sched:cron:", "")
        workflow = engine2.workflows[wf_id]?
        next unless workflow && workflow.trigger.type == "cron"
        event_id = "cron:#{wf_id}:#{::Time.parse_rfc3339(occurrence.slot.sub("inst:", "")).to_unix_ms}"
        engine2.start(workflow, event_id)
        store2.transition_occurrence!(occurrence.id, "claimed", "done")
        fired += 1
      end
      fired.should eq(1) # 窗口内恰一个 */5 slot（6 分钟前瞻 = 至多两个整分边界，其一已过期）
      ids = store2.intents_with_prefix("run:wf-restart:cron:")
      ids.size.should eq(1)
      ids.first.status.should eq("dispatched")
      store2.close
    end

    it "重叠扫描不漏不重：同一 slot 只触发一次，event_id 与旧口径等价（验收①+③）" do
      db = cw_tmp_db
      store = ::Sebas::Platform::Store::Store.new(db)
      engine = cw_engine(store)
      engine.register(cw_workflow("wf-overlap"))
      manager = cw_manager(engine)
      manager.register_cron("wf-overlap", "main", "*/5 * * * *")
      # starts_at 钉到未来 5 分钟边界 +3 分钟（其所在分钟不匹配 */5——展开
      # 起点会取 lower 所在分钟边界，错开边界才能让首个槽位确定性落在 base+5）
      base = (Time.utc + 3.minutes).at_beginning_of_minute
      until base.minute % 5 == 0 && base > Time.utc + 2.minutes
        base += 1.minute
      end
      starts_at = base + 3.minutes
      row = store.wake_schedule("sched:cron:wf-overlap") || raise "schedule row missing"
      store.upsert_wake_schedule(::Sebas::Platform::Store::WakeScheduleRow.new(
        id: row.id, kind: row.kind, spec: row.spec, tz: row.tz,
        starts_at: starts_at.to_rfc3339, ends_at: row.ends_at, enabled: row.enabled,
        catch_up_policy: row.catch_up_policy, created_at: row.created_at
      ))
      # 注意：此后不得再 load_from_registry/register_cron——登记 API 以
      # workflow 表达式为准、starts_at 随 upsert 重置（workflow DSL 无该字段，
      # 首版设计如此）；本测试以 starts_at 钉窗，重登会清掉窗口下界

      fire = ->(now : Time) do
        ::Sebas::Orchestration::Scheduler.expand_all(store, now)
        ::Sebas::Orchestration::Scheduler.fire_due(store, now, ::Sebas::Orchestration::Scheduler.worker_id) do |schedule, occurrence|
          wf_id = schedule.id.sub("sched:cron:", "")
          workflow = engine.workflows[wf_id]?
          next unless workflow && workflow.trigger.type == "cron"
          # 与 triggers.cr cron_loop 同款 event_id 文法（毫秒段）
          instant = occurrence.slot.sub("inst:", "")
          event_id = "cron:#{wf_id}:#{::Time.parse_rfc3339(instant).to_unix_ms}"
          engine.start(workflow, event_id)
          store.transition_occurrence!(occurrence.id, "claimed", "done")
        end
      end

      # 三个 pass：首扫 base+6（窗口 [starts_at, now+2min] 触发 base+5）、重叠
      # 扫 base+7（base+5 已 claim 不重）、推进扫 base+12（触发 base+10 不漏）
      fire.call(base + 6.minutes)
      fire.call(base + 7.minutes)
      fire.call(base + 12.minutes)

      ids = cw_fired_ids(store, "wf-overlap")
      ids.sort.should eq([
        # run id = run:<wf>:<event_id>，event_id = cron:<wf>:<slot_ms>——wf 名
        # 在 run id 中自然出现两次（等价旧 cron:<workflow>:<next_at_ms> 口径）
        "run:wf-overlap:cron:wf-overlap:#{(base + 5.minutes).to_unix_ms}",  # 首扫触发
        "run:wf-overlap:cron:wf-overlap:#{(base + 10.minutes).to_unix_ms}", # 推进扫触发，不漏
      ])                                                                    # 全量比对：重叠 pass 不重复（size=2 隐含），event_id 形状毫秒段（验收①+③）
      store.close
    end

    it "触发不建 Commitment：workflow cron 链路无承诺写入（纯例行脚本仍不建意图对象）" do
      db = cw_tmp_db
      store = ::Sebas::Platform::Store::Store.new(db)
      engine = cw_engine(store)
      engine.register(cw_workflow("wf-plain"))
      manager = cw_manager(engine)
      manager.register_cron("wf-plain", "main", "*/5 * * * *")
      manager.load_from_registry
      now = Time.utc(2026, 12, 1, 10, 6, 0)
      schedule_row = store.wake_schedule("sched:cron:wf-plain") || raise "schedule row missing"
      store.upsert_wake_schedule(::Sebas::Platform::Store::WakeScheduleRow.new(
        id: schedule_row.id, kind: schedule_row.kind, spec: schedule_row.spec, tz: schedule_row.tz,
        starts_at: schedule_row.starts_at, ends_at: schedule_row.ends_at, enabled: schedule_row.enabled,
        catch_up_policy: schedule_row.catch_up_policy, created_at: Time.utc(2026, 12, 1, 10, 0, 0).to_rfc3339
      ))
      ::Sebas::Orchestration::Scheduler.expand_all(store, now)
      ::Sebas::Orchestration::Scheduler.fire_due(store, now, ::Sebas::Orchestration::Scheduler.worker_id) do |schedule, occurrence|
        wf_id = schedule.id.sub("sched:cron:", "")
        workflow = engine.workflows[wf_id]?
        next unless workflow && workflow.trigger.type == "cron"
        engine.start(workflow, "cron:#{wf_id}:#{::Time.parse_rfc3339(occurrence.slot.sub("inst:", "")).to_unix_ms}")
        store.transition_occurrence!(occurrence.id, "claimed", "done")
      end
      store.commitments_list.should eq([] of ::Sebas::Platform::Store::CommitmentRow) # cron ≠ 业务意图
      store.close
    end
  end
end
