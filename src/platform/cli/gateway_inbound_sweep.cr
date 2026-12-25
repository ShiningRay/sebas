# inbound_raw 启动与周期清理接线（M12.3-WP3 #1040；契约
# email-inbound-normalization.md §5.5）：启动同步一轮，此后按间隔（默认 1h）
# 周期执行；停机时唤醒退出，避免遗留常驻协程。
module Sebas
  module Platform
    module CLI
      module GatewayInboundSweep
        Log                                = Sebas::Log.for("gateway")
        DEFAULT_INBOUND_RAW_SWEEP_INTERVAL = 1.hour

        property inbound_raw_sweep_interval : Time::Span = DEFAULT_INBOUND_RAW_SWEEP_INTERVAL
        property? inbound_raw_sweep_enabled : Bool = true

        @inbound_sweep_wake : Channel(Nil)? = nil
        @inbound_sweep_started : Atomic(Bool)? = nil
        @inbound_sweep_stopping : Atomic(Bool)? = nil

        def start_inbound_raw_sweep : Nil
          return unless @inbound_raw_sweep_enabled
          started = (@inbound_sweep_started ||= Atomic(Bool).new(false))
          return if started.swap(true)
          stopping = (@inbound_sweep_stopping ||= Atomic(Bool).new(false))
          stopping.set(false)
          wake = (@inbound_sweep_wake ||= Channel(Nil).new(1))
          sweep_inbound_raw_once
          spawn(name: "sebas-inbound-raw-sweep") do
            until stopping.get
              select
              when wake.receive
                break if stopping.get
              when timeout(@inbound_raw_sweep_interval)
                sweep_inbound_raw_once unless stopping.get
              end
            end
          end
        end

        def stop_inbound_raw_sweep : Nil
          started = @inbound_sweep_started
          return unless started && started.swap(false)
          (@inbound_sweep_stopping ||= Atomic(Bool).new(false)).set(true)
          if wake = @inbound_sweep_wake
            select
            when wake.send(nil)
            else
            end
          end
        end

        # 单轮 sweep（启动、周期与 spec 直调共用）；异常只告警不抛出。
        def sweep_inbound_raw_once(now : ::Time = ::Time.utc) : ::Sebas::Platform::Store::InboundRawSweepReport?
          report = @store.sweep(now, @config.inbound_raw.retain_days)
          Log.info do
            "inbound_raw sweep: rows_deleted=#{report.rows_deleted} files_deleted=#{report.files_deleted} " \
            "dirs_deleted=#{report.dirs_deleted} orphan_files=#{report.orphan_files_deleted} " \
            "orphan_dirs=#{report.orphan_dirs_deleted} temp_files=#{report.temp_files_deleted} " \
            "missing_files=#{report.missing_files} failures=#{report.failures}"
          end
          report
        rescue ex : ::Exception
          Log.warn { "inbound_raw sweep failed: #{ex.class}" }
          nil
        end
      end
    end
  end
end
