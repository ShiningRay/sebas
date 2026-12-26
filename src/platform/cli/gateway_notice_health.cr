require "json"
require "../../orchestration/notices/notices"
require "../bus/bus"

# 账号健康自动源接线（M12.6-WP4 #1068，契约 agent-broadcast-notices.md §5.5）：
# 消费总线 health.* 转换 → HealthMerger 窗口/冷却 → Broadcaster 发布
# kind=account.health 广播（经 admit_notice 进入 notice 会话链路）。
# 全部观察/flush 异常隔离并只记 WARN；日志不含正文与凭据。
module Sebas
  module Platform
    module CLI
      module GatewayNoticeHealth
        Log = Sebas::Log.for("gateway")

        property notice_health_clock : Proc(::Time) = -> { ::Time.utc }
        property notice_health_poll_interval : Time::Span = 100.milliseconds

        @notice_health : ::Sebas::Orchestration::Notices::HealthMerger? = nil
        @notice_health_started : Atomic(Bool)? = nil
        @notice_health_stopping : Atomic(Bool)? = nil
        @notice_health_wake : Channel(Nil)? = nil

        private def wire_notice_health : Nil
          @notice_health = ::Sebas::Orchestration::Notices::HealthMerger.new(
            window_ms: @config.notices.health_window_ms,
            cooldown_ms: @config.notices.source_cooldown_ms,
            clock: -> { @notice_health_clock.call }
          )
        end

        def notice_health_merger : ::Sebas::Orchestration::Notices::HealthMerger
          @notice_health || raise "notice health merger not wired"
        end

        def health_merger : ::Sebas::Orchestration::Notices::HealthMerger
          notice_health_merger
        end

        def notice_health_flush_interval : Time::Span
          @notice_health_poll_interval
        end

        def notice_health_flush_interval=(value : Time::Span) : Time::Span
          @notice_health_poll_interval = value
        end

        def start_notice_health : Nil
          started = (@notice_health_started ||= Atomic(Bool).new(false))
          return if started.swap(true)
          stopping = (@notice_health_stopping ||= Atomic(Bool).new(false))
          stopping.set(false)
          wake = (@notice_health_wake ||= Channel(Nil).new(1))
          spawn(name: "sebas-notice-health-flush") do
            until stopping.get
              begin
                flush_notice_health
              rescue ex : ::Exception
                Log.warn { "account health notice flush loop failed: #{ex.class}" }
              end
              select
              when wake.receive
                break if stopping.get
              when timeout(@notice_health_poll_interval)
              end
            end
          end
        end

        def stop_notice_health : Nil
          started = @notice_health_started
          return unless started && started.swap(false)
          (@notice_health_stopping ||= Atomic(Bool).new(false)).set(true)
          if wake = @notice_health_wake
            select
            when wake.send(nil)
            else
            end
          end
        end

        # 总线 AccountEvent 观察入口（consume_bus 在既有 tap/trigger 之后调用）；
        # enabled=false 时不收集自动源（并清空尚未发射的窗口）；异常只 WARN。
        def observe_account_health_event(event : ::Sebas::Platform::Bus::AccountEvent,
                                         now : ::Time? = nil) : Bool
          config = @config.notices
          merger = @notice_health
          return false unless merger
          unless config.enabled?
            merger.clear
            return false
          end
          merger.configure(config.health_window_ms, config.source_cooldown_ms)
          merger.observe(event, now || @notice_health_clock.call)
        rescue ex : ::Exception
          Log.warn { "account health notice observe failed: #{ex.class}" }
          false
        end

        def observe_notice_health_event(event : ::Sebas::Platform::Bus::AccountEvent,
                                        now : ::Time? = nil) : Bool
          observe_account_health_event(event, now)
        end

        # 到期窗口 flush（后台 fiber ≤1s 轮询；测试可直调注入 now）。校验/上限
        # 拒绝（body 超 max_body_bytes、目标超 max_targets）只记 WARN 不落广播、
        # 不静默截断；其余异常逐窗隔离，不影响其他窗口或总线消费。
        def flush_notice_health(now : ::Time? = nil) : Array(::Sebas::Orchestration::Notices::BroadcastReceipt)
          receipts = [] of ::Sebas::Orchestration::Notices::BroadcastReceipt
          begin
            config = @config.notices
            merger = @notice_health
            return receipts unless merger
            unless config.enabled?
              merger.clear
              return receipts
            end
            merger.configure(config.health_window_ms, config.source_cooldown_ms)
            at = now || @notice_health_clock.call
            windows = merger.flush_due(at)
            return receipts if windows.empty?
            limits = ::Sebas::Orchestration::Notices::Limits.new(
              max_targets: config.max_targets, max_body_bytes: config.max_body_bytes
            )
            targets = @config.agents.keys
            windows.each do |window|
              emit_health_window(window, limits, targets, at, receipts)
            end
            receipts
          rescue ex : ::Exception
            Log.warn { "account health notice flush failed: #{ex.class}" }
            receipts
          end
        end

        private def emit_health_window(window : ::Sebas::Orchestration::Notices::HealthMerger::Window,
                                       limits : ::Sebas::Orchestration::Notices::Limits,
                                       targets : Array(String), at : ::Time,
                                       receipts : Array(::Sebas::Orchestration::Notices::BroadcastReceipt)) : Nil
          request = ::Sebas::Orchestration::Notices::Broadcast.new(
            window.broadcast_id, window.kind, window.severity, window.title,
            window.body, window.source, window.created_at, targets
          )
          receipt = emit_health_broadcast(request, limits, at)
          receipts << receipt
          Log.info do
            "account health notice emitted (broadcast_id=#{receipt.broadcast_id} " \
            "total=#{receipt.total} accepted=#{receipt.accepted} " \
            "duplicate=#{receipt.duplicate} rejected=#{receipt.rejected.size} " \
            "skipped=#{receipt.skipped.size})"
          end
        rescue ex : ::Sebas::Orchestration::Notices::ValidationError
          Log.warn do
            "account health notice rejected (broadcast_id=#{window.broadcast_id} code=#{ex.code})"
          end
        rescue ex : ::Sebas::Orchestration::Notices::BroadcastConflictError
          Log.warn do
            "account health notice conflict (broadcast_id=#{window.broadcast_id} code=#{ex.code})"
          end
        rescue ex : ::Sebas::Orchestration::Notices::Error
          Log.warn do
            "account health notice failed (broadcast_id=#{window.broadcast_id} code=#{ex.code})"
          end
        rescue ex : ::Exception
          Log.warn do
            "account health notice failed (broadcast_id=#{window.broadcast_id} class=#{ex.class})"
          end
        end

        private def emit_health_broadcast(request : ::Sebas::Orchestration::Notices::Broadcast,
                                          limits : ::Sebas::Orchestration::Notices::Limits,
                                          at : ::Time) : ::Sebas::Orchestration::Notices::BroadcastReceipt
          broadcaster = ::Sebas::Orchestration::Notices::Broadcaster.new(@store, limits)
          cache = {} of String => ::Sebas::Orchestration::Notices::Broadcast
          broadcaster.emit(request, limits, at) do |row|
            stored = cache[row.broadcast_id] ||= @store.broadcast(row.broadcast_id)
            admit_notice(::Sebas::Orchestration::Notices::Delivery.build(row, stored))
          end
        end
      end
    end
  end
end
