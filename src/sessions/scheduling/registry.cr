# frozen_string_literal: true

require "json"
require "log"
require "../../log"
require "./envelope"
require "./scheduler"

module Sebas
  module Sessions
    module Scheduling
      class Registry
        Log = Sebas::Log.for("scheduling.registry")

        @mutex = Mutex.new
        @schedulers = {} of String => SessionScheduler
        @dispatch_handler : SessionScheduler::DispatchFn? = nil

        def initialize(@store : ::Sebas::Platform::Store::Store)
        end

        # 装配接线（gateway initialize 在 build_pool 之后调用）
        def dispatch_handler=(fn : SessionScheduler::DispatchFn) : Nil
          @dispatch_handler = fn
        end

        # 状态迁移事件桥（M4.5-WP6 SSE）：转发到每个 scheduler（含已有与新建）
        @on_transition : Proc(String, ::JSON::Any, Nil)?

        def on_transition=(fn : Proc(String, ::JSON::Any, Nil)?) : Nil
          @mutex.synchronize do
            @on_transition = fn
            @schedulers.each_value(&.on_transition=(fn))
          end
        end

        # 批次阶段单调时钟采样器桥（M6.6-WP2 #352）：独立于 SSE tap，共享单进程单调时钟域
        @stage_clock : StageClock? = nil

        def stage_clock=(clock : StageClock?) : Nil
          @mutex.synchronize do
            @stage_clock = clock
            @schedulers.each_value(&.stage_clock=(clock))
          end
        end

        def admit(env : InputEnvelope) : AdmissionReceipt
          scheduler_for(env.session_key).admit(env)
        end

        # ---- 统一 admission 注入入口（M5.2-WP2 #70）----
        #
        # 提醒投递与工作输入与用户消息走同一 Scheduler#admit：同一批次聚合、
        # 同一字节预算（SealThenNew/Reject）、同一去重与容量守卫（§5.4「通知
        # 与工作输入不得绕过统一 admission」）。source 仅接受保留注入值
        # （reminder/work），渠道输入不得冒充——fail-closed 拒绝并审计。
        # 主循环接线（Delivery 面 → 本入口）归 M5.2 后续包，本卡先冻结口径。
        def inject_reminder(session_key : String, event_id : String, payload : String,
                            policy_snapshot : PolicySnapshot, sender : String = "sebas",
                            source_occurred_at : String? = nil) : AdmissionReceipt
          inject("reminder", session_key, event_id, payload, policy_snapshot, sender, source_occurred_at)
        end

        def inject_work(session_key : String, event_id : String, payload : String,
                        policy_snapshot : PolicySnapshot, sender : String = "sebas",
                        source_occurred_at : String? = nil) : AdmissionReceipt
          inject("work", session_key, event_id, payload, policy_snapshot, sender, source_occurred_at)
        end

        # CLI 用户消息注入（M12.5-WP0 #1054 裁决 A）：固定 source/sender=cli 的
        # 包装，经统一 inject 进 admission（同一批次/字节预算/去重与容量守卫，
        # admission.inject 审计沿用）。管理面 messages.send 是唯一调用方。
        def inject_cli(session_key : String, event_id : String, payload : String,
                       policy_snapshot : PolicySnapshot) : AdmissionReceipt
          inject("cli", session_key, event_id, payload, policy_snapshot, "cli")
        end

        # 通用注入入口（公开）：source 须为保留注入值——后续注入面（M5.3 管理
        # 面等）一律经此进入，渠道 source 冒充注入在入口即拒（fail-closed）。
        def inject(source : String, session_key : String, event_id : String,
                   payload : String, policy_snapshot : PolicySnapshot,
                   sender : String = "sebas", source_occurred_at : String? = nil) : AdmissionReceipt
          unless ::Sebas::Sessions::Scheduling.injectable_source?(source)
            # 旁路冻结断言（卡面验收②）：非保留注入值的「注入」直接拒绝并留审计
            @store.ledger_append("admission:#{session_key}", "admission.inject_rejected",
              %({"source": #{source.to_json}, "event_id": #{event_id.to_json}, "reason": "source_not_injectable"}))
            Log.error { "inject rejected: source #{source} 不在保留注入值集（session=#{session_key} event=#{event_id}）" }
            raise ::Sebas::Platform::Store::StoreError.new(
              "inject source 非保留注入值（#{source}）：提醒与工作输入必须经 reminder/work 统一 admission")
          end
          envelope = InputEnvelope.new(
            event_id, session_key, source, sender, 0,
            ::Time.utc.to_rfc3339, source_occurred_at, payload, policy_snapshot
          )
          receipt = admit(envelope)
          # 审计（卡面验收②「被拒并有审计」的写入侧）：注入路径留账本痕迹；
          # 绕过本入口的直写不产生该条目（审计差异即旁路证据）
          @store.ledger_append("admission:#{session_key}", "admission.inject",
            %({"source": #{source.to_json}, "event_id": #{event_id.to_json}, "batch_id": #{receipt.batch_id.to_json}, "status": #{receipt.status.to_json}}))
          receipt
        end

        def batch_done(session_key : String, batch_id : String, failed_event_ids : Array(String) = [] of String) : Nil
          scheduler_for(session_key).batch_done(batch_id, failed_event_ids)
        end

        def batch_crashed(session_key : String, batch_id : String) : Nil
          scheduler_for(session_key).batch_crashed(batch_id)
        end

        # 启动重派：对有持久待发批次的会话逐个 kick（空闲守卫在 scheduler 内）
        def recover_dispatch : Int32
          sessions = @store.recoverable_batches.map(&.session_key)
          sessions.uniq!
          sessions.each { |session_key| scheduler_for(session_key).dispatch_if_idle }
          sessions.size
        end

        def shutdown : Nil
          @mutex.synchronize { @schedulers.each_value(&.shutdown) }
        end

        # seal 扫描转发：对所有 scheduler 执行 seal_due（定时器调用入口，#5）
        def seal_due(now_ms : Int64? = nil) : Int32
          total = 0
          @mutex.synchronize { @schedulers.each_value { |scheduler| total += scheduler.seal_due(now_ms) } }
          total
        end

        # 测试/观测面：指定会话的 scheduler（不存在则 nil）
        def scheduler?(session_key : String) : SessionScheduler?
          @mutex.synchronize { @schedulers[session_key]? }
        end

        def scheduler_for(session_key : String) : SessionScheduler
          @mutex.synchronize do
            @schedulers[session_key] ||= begin
              scheduler = SessionScheduler.new(session_key, @store,
                ->(key : String, payload : String) { dispatch_to_pool(key, payload) })
              scheduler.on_transition = @on_transition
              scheduler.stage_clock = @stage_clock
              scheduler
            end
          end
        end

        # queue.flush（M4.5-WP6）：collecting 桶强制封冻 + 立即派发
        def flush_session(session_key : String) : Int32
          scheduler = scheduler_for(session_key)
          sealed = scheduler.flush_all_buckets
          scheduler.dispatch_if_idle
          sealed
        end

        # 控制命令 /flush（M6.5-WP3 #266）：只封存指定发送者（可按来源收窄）
        # 的 collecting 桶——与管理面 flush_session 的「整会话 flush」区分开，
        # 避免一个发送者 seal 他人批次。返回封存的 batch_id；nil = 无匹配桶。
        def flush_current_bucket(session_key : String, sender : String,
                                 source : String? = nil) : String?
          batch_id = scheduler_for(session_key).flush_current_bucket(sender, source)
          scheduler_for(session_key).dispatch_if_idle if batch_id
          batch_id
        end

        # metrics.scheduling：内存计数器快照
        def session_metrics(session_key : String) : Hash(String, Int64)
          scheduler_for(session_key).metrics_snapshot
        end

        # 在途批次（运行中 batch id；无则 nil）
        def in_flight_batch(session_key : String) : String?
          scheduler_for(session_key).in_flight_batch
        end

        # pending 概览（持久 batches/bytes，store 聚合）
        def pending_load(session_key : String) : ::JSON::Any
          load = @store.pending_load(session_key)
          JSON.parse({batches: load.batches, bytes: load.bytes}.to_json)
        end

        private def dispatch_to_pool(session_key : String, payload : String) : Nil
          handler = @dispatch_handler
          raise "scheduling dispatch handler not wired (registry assembled before pool)" unless handler
          handler.call(session_key, payload)
        end
      end
    end
  end
end
