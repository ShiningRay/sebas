require "json"
require "../../platform/bus/bus"
require "../../platform/store/store"
require "../engine"
require "../dsl/dsl"
require "./cron"
require "../scheduler/persistent_scheduler"
require "../../log"

# 触发器统一（M2-WP3，design.md §7.1）：cron/消息事件/账号事件/webhook 归一为
# 触发源 → engine.start(workflow, trigger_event_id)。
# A10 改造点：cron owner 加账号维度——cron key = agent:workflow，投递经 run intent 幂等。
# M5.1-WP3：cron 从进程内 @cron_jobs 内存表（重启即丢、扫描循环单点）改为
# 持久调度——workflow cron 表达式登记为 wake_schedules 行（sched:cron:<wf>，
# 幂等 upsert），扫描循环经 Scheduler 窗口展开 + 原子 claim 触发；停机期间
# 错过的实例按 schedule 的 catch_up_policy 补跑（skip/coalesce/catch_up）。
module Sebas
  module Orchestration
    class TriggerManager
      Log = Sebas::Log.for("orchestration.triggers")

      @webhook_names = Set(String).new
      @mutex = Mutex.new
      @running = Atomic(Bool).new(false)

      # 恢复派发器（M10-WP3 #831）：cron 循环每轮消费 dispatch_due（与 wake
      # 展开同节拍）；nil（缺省）= 不接自动恢复，既有调用方行为不变。
      def initialize(@engine : Engine, @bus : ::Sebas::Platform::Bus::Bus,
                     @recovery : RecoveryDispatcher? = nil)
      end

      # 触发面全量重载（M9.2-WP2 #709 热重载）：webhook 名集合先清空再按当前
      # 注册表重建——workflow 删除/改型后旧 webhook 名即时失效（不重启）；
      # cron 行由 load_from_registry 的对账逻辑停用/重建。幂等，可反复调用。
      def reload! : Nil
        @mutex.synchronize { @webhook_names.clear }
        load_from_registry
      end

      # 从注册的 workflows 装载触发源
      def load_from_registry : Nil
        cron_workflows = Set(String).new
        @engine.workflows.each_value do |workflow|
          case workflow.trigger.type
          when "cron"
            begin
              # 表达式合法性预检（aD5X：无效表达式只跳过该 workflow，不中断其余）
              Cron.parse(workflow.trigger.schedule)
            rescue ex : Cron::CronError
              Log.error(exception: ex) { "cron schedule invalid, trigger skipped: #{workflow.id}" }
              next
            end
            cron_workflows << workflow.id
            register_cron(workflow.id, "main", workflow.trigger.schedule)
          when "webhook"
            @mutex.synchronize { @webhook_names << workflow.trigger.source }
          end
        end
        # 装载期对账（#348 review）：workflow 已移除或已改非 cron 触发的持久
        # 计划停用——保留行与历史实例（改回 cron 可复启），仅不再展开/认领，
        # 否则改型后的旧 cron 会继续周期触发
        @engine.store.wake_schedules(enabled_only: true).each do |schedule|
          next unless schedule.id.starts_with?("sched:cron:")
          wf_id = schedule.id.sub("sched:cron:", "")
          unless cron_workflows.includes?(wf_id)
            @engine.store.disable_wake_schedule(schedule.id)
            Log.info { "stale cron schedule disabled: #{schedule.id}" }
          end
        end
      end

      # 登记 cron 触发源（持久化：upsert wake_schedules 行，重登覆盖新表达式）。
      # next_at 参数是旧内存表时代的测试注入口；持久调度下到期时刻由 Scheduler
      # 窗口展开按表达式现算——参数保留兼容旧调用点，不再消费。
      # agent_id 旧 owner 维度：workflow_id 本身承载归属，表内不再冗余。
      def register_cron(workflow_id : String, agent_id : String, expr : String, next_at : Time? = nil) : Nil
        @engine.store.upsert_wake_schedule(
          ::Sebas::Platform::Store::WakeScheduleRow.new(
            id: "sched:cron:#{workflow_id}", kind: "cron", spec: expr,
            tz: nil, starts_at: nil, ends_at: nil, enabled: true,
            catch_up_policy: "coalesce", created_at: ::Time.utc.to_rfc3339
          )
        )
        Log.info { "cron registered: #{workflow_id} (#{expr})" }
      end

      def webhook?(name : String) : Bool
        @mutex.synchronize { @webhook_names.includes?(name) }
      end

      # 外部 webhook 唤醒（§9.2 POST /hooks/<name>；HTTP admin 调用）。
      # event_id 优先取外部 Idempotency-Key 派生值（重试幂等，M4.5-WP5）；
      # 缺省用明确的服务端一次接收 ID——不宣称跨重试去重（原 SHA1+时间戳
      # 每次重试生成新 id，非幂等语义移除）
      def fire_webhook(name : String, payload : String, event_id : String? = nil,
                       ctx_session : String? = nil) : Bool
        wf_id = nil
        @mutex.synchronize do
          next unless @webhook_names.includes?(name)
          wf_id = @engine.workflows.values.find { |workflow| workflow.trigger.type == "webhook" && workflow.trigger.source == name }.try(&.id)
        end
        return false unless wf_id
        final_event = event_id || "webhook:#{name}:recv-#{::Random::Secure.hex(8)}"
        # 显式会话（hook 路径已按 workflow.agent 派生）优先，缺省由 Engine 派生
        # （M9.6-WP4 #739，契约 §8 不变量 3–4）
        @engine.start(@engine.workflows[wf_id], final_event, ctx_session: ctx_session) != nil
      end

      # 消息/账号事件触发：bus 消费循环调用；source 与事件形状匹配（通配尾段）
      def match_event(source : String, channel_type : String, event_kind : String) : Bool
        return false unless source.present?
        return true if source == "*"
        return true if source == "#{channel_type}.#{event_kind}"
        return true if source.starts_with?(channel_type + ".") && source.ends_with?("*")
        false
      end

      # cron 扫描循环启动（#952：此前全仓无调用点，cron/恢复扫描从不运行）。
      # bus 事件（event/account 触发）不经本循环——总线是单 Channel 竞争消费，
      # TriggerManager 自建消费者会与宿主（gateway consume_bus）互抢事件，
      # 由宿主消费循环内联调 dispatch_event（§7.1 inbox-triage 形态：event
      # workflow 与聊天路由并存观察同一事件流）。
      def start : Nil
        return if @running.swap(true)
        load_from_registry
        spawn(name: "sebas-triggers-cron") { cron_loop }
      end

      def stop : Nil
        @running.set(false)
      end

      # 事件触发派发（宿主总线消费循环内联调用，#952）：InboundMessage 匹配
      # event 触发（通配尾段），AccountEvent 匹配 account 触发。幂等由
      # engine.start 的 intent 提交级去重兜底（同事件重投不重跑）。
      def dispatch_event(event : ::Sebas::Platform::Bus::Event) : Nil
        case event
        when ::Sebas::Platform::Bus::InboundMessage
          @engine.workflows.each_value do |workflow|
            next unless workflow.trigger.type == "event"
            next unless match_event(workflow.trigger.source, event.channel_type, "message.received")
            @engine.start(workflow, event.event_id, ctx_session: @engine.ctx_session_for(workflow))
          end
        when ::Sebas::Platform::Bus::AccountEvent
          @engine.workflows.each_value do |workflow|
            next unless workflow.trigger.type == "account"
            next unless workflow.trigger.source == event.kind || workflow.trigger.source == "*"
            @engine.start(workflow, event.event_id, ctx_session: @engine.ctx_session_for(workflow))
          end
        end
      end

      # cron 循环（M5.1-WP3 持久化）：窗口展开（幂等，重叠窗由 slot 唯一约束
      # 去重）→ 到期 occurrence 原子 claim（恰一胜，停机欠账按策略补跑）→
      # engine.start（intent 幂等防重）。event_id 形状与旧内存表时代一致
      # （cron:<workflow>:<slot 毫秒>），下游 run 前缀查询不受影响。
      private def cron_loop : Nil
        worker = Scheduler.worker_id
        while @running.get
          now = ::Time.utc
          begin
            Scheduler.expand_all(@engine.store, now)
            Scheduler.fire_due(@engine.store, now, worker) do |schedule, occurrence|
              wf_id = schedule.id.sub("sched:cron:", "")
              next unless workflow = @engine.workflows[wf_id]?
              # 消费期守卫（#348 review）：装载后被改型的 workflow 不再消费
              next unless workflow.trigger.type == "cron"
              event_id = "cron:#{wf_id}:#{slot_unix_ms(occurrence.slot)}"
              Log.info { "cron fired: #{wf_id} (slot #{occurrence.slot})" }
              # 显式传派生值（同一 Engine 单点，不复制会话串）——M9.6-WP4 #739
              @engine.start(workflow, event_id, ctx_session: @engine.ctx_session_for(workflow))
              # 消费面持久接收已完成（engine intent 幂等兜底重复投递）：
              # occurrence 收口 done——崩溃在收口前由租约过期回收重投（#348 review）
              @engine.store.transition_occurrence!(occurrence.id, "claimed", "done")
            end
            # 恢复到期扫描（M10-WP3 #831）：同一循环节拍消费 dispatch_due——
            # 单轮异常由下方 rescue 兜住，不影响 wake 展开（CodeRabbit 同口径）
            @recovery.try(&.dispatch_due)
          rescue ex : Cron::CronError
            # 单轮展开失败不终止扫描循环（下轮重试；表达式无效在登记期已拦）
            Log.error(exception: ex) { "scheduler pass failed: #{ex.message}" }
          end
          sleep 1.second # 扫描粒度：分钟级 cron 足够，等待窗口友好
        end
      end

      # slot 形如 inst:<rfc3339>；转事件 id 用的毫秒时间戳（与旧 next_at.to_unix_ms 同形）
      private def slot_unix_ms(slot : String) : Int64
        instant = slot.starts_with?("inst:") ? slot[5..] : slot
        ::Time.parse_rfc3339(instant).to_unix_ms
      rescue
        # 非 inst 形 slot（缺口实例不进唤醒链；防御性兜底取当前毫秒保 event_id 可用）
        ::Time.utc.to_unix_ms
      end
    end
  end
end
