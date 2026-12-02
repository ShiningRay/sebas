require "json"

# 批次阶段单调时钟采样 API（M6.6-WP2，#352；契约 runtime-benchmark.md §3.1）。
#
# 职责边界：
# - harness 以同一进程、同一单调时钟域在内存中记录 admission / dispatch / settle 时刻，
#   关联 run_id / scenario_id / event_id / batch_id / attempt；
# - 持久墙钟（session_batches.dispatched_at / settled_at）仅作批次级对账，不入样本，
#   也不作精确差值；跨进程样本明确标记且无时钟转换证据时不合并精确差值；
# - 采样器失败必须显式进入 failures，绝不静默吞掉，也绝不生成零延迟伪数据；
# - attempt 单调递增：同 batch_id 每次成功 Queued→Running 独立占一条样本，绝不覆盖合并；
# - 与 SSE tap 解耦，不新增权威 events 表。
module Sebas
  module Sessions
    module Scheduling
      CLOCK_DOMAIN_MONOTONIC     = "monotonic_single_process"
      CLOCK_DOMAIN_CROSS_PROCESS = "cross_process_marked"
      CLOCK_DOMAIN_UNMEASURED    = "unmeasured"

      record SamplerFailure, code : String, stage : String, message : String

      # 单事件 admission 采样：记录每条输入入批的单调时刻（多消息 debounce 批可逐条对账）
      record EventAdmission,
        run_id : String,
        scenario_id : String,
        event_id : String,
        batch_id : String,
        admitted_monotonic_ms : Float64?,
        missing_reason : String?

      # 单批次单次 attempt 阶段样本（仅含单调时钟域与关联键，不携带墙钟字段）
      record StageSample,
        run_id : String,
        scenario_id : String,
        batch_id : String,
        event_ids : Array(String),
        attempt : Int32,
        clock_domain : String,
        cross_process : Bool,
        admitted_monotonic_ms : Float64?,
        dispatched_monotonic_ms : Float64?,
        settled_monotonic_ms : Float64?,
        outcome : String?,
        missing_reason : String? do
        # 同进程单调域才允许求段差；缺端点、跨进程或时钟倒退一律返回 nil（禁伪造 0.0）
        def queue_wait_ms : Float64?
          monotonic_diff(admitted_monotonic_ms, dispatched_monotonic_ms)
        end

        def exec_duration_ms : Float64?
          monotonic_diff(dispatched_monotonic_ms, settled_monotonic_ms)
        end

        def end_to_end_ms : Float64?
          monotonic_diff(admitted_monotonic_ms, settled_monotonic_ms)
        end

        private def monotonic_diff(start_ms : Float64?, end_ms : Float64?) : Float64?
          return if cross_process || clock_domain != CLOCK_DOMAIN_MONOTONIC
          return unless start_ms && end_ms
          diff = end_ms - start_ms
          diff >= 0.0 ? diff : nil
        end

        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "run_id", run_id
            json.field "scenario_id", scenario_id
            json.field "batch_id", batch_id
            json.field "event_ids", event_ids
            json.field "attempt", attempt
            json.field "clock_domain", clock_domain
            json.field "cross_process", cross_process
            if admitted = admitted_monotonic_ms
              json.field "admitted_monotonic_ms", admitted
            end
            if dispatched = dispatched_monotonic_ms
              json.field "dispatched_monotonic_ms", dispatched
            end
            if settled = settled_monotonic_ms
              json.field "settled_monotonic_ms", settled
            end
            if status = outcome
              json.field "outcome", status
            end
            if reason = missing_reason
              json.field "missing_reason", reason
            end
          end
        end
      end

      # 批次阶段单调时钟采样器（线程安全，供单进程多会话 Registry / SessionScheduler 共享）。
      # 默认使用首读锚定的 Time.instant 相对毫秒；spec 可注入确定性单调步进钟或故障钟。
      class StageClock
        private class AttemptState
          property attempt : Int32
          property? cross_process : Bool
          property dispatched_monotonic_ms : Float64?
          property settled_monotonic_ms : Float64?
          property outcome : String?
          property missing_reason : String?
          property? closed : Bool

          def initialize(@attempt : Int32, @cross_process : Bool = false,
                         @dispatched_monotonic_ms : Float64? = nil,
                         @missing_reason : String? = nil)
            @settled_monotonic_ms = nil
            @outcome = nil
            @closed = false
          end
        end

        getter run_id : String
        getter scenario_id : String
        getter clock_domain : String

        @mutex = Mutex.new
        @clock : (-> Float64)
        @admitted = Hash(String, Float64).new
        @admission_missing = Hash(String, String).new
        @batch_events = Hash(String, Array(String)).new
        @event_admissions = Array(EventAdmission).new
        @attempts = Hash(String, Array(AttemptState)).new
        @failures = Array(SamplerFailure).new
        @has_cross_process = false

        def initialize(@run_id : String, @scenario_id : String,
                       @clock : (-> Float64) = StageClock.default_clock,
                       @clock_domain : String = CLOCK_DOMAIN_MONOTONIC)
          @has_cross_process = (@clock_domain == CLOCK_DOMAIN_CROSS_PROCESS)
        end

        # 生产默认单调时钟：首读锚定 Time.instant，返回单调递增相对毫秒
        def self.default_clock : (-> Float64)
          first : ::Time::Instant? = nil
          -> do
            now = ::Time.instant
            base = first
            if base.nil?
              first = now
              0.0
            else
              (now - base).total_milliseconds
            end
          end
        end

        def failures : Array(SamplerFailure)
          @mutex.synchronize { @failures.dup }
        end

        def event_admissions : Array(EventAdmission)
          @mutex.synchronize { @event_admissions.dup }
        end

        # admission 观测点：输入与批次同事务提交成功后调用
        def record_admission(batch_id : String, event_id : String? = nil) : Nil
          @mutex.synchronize do
            if eid = event_id
              events = (@batch_events[batch_id] ||= Array(String).new)
              events << eid unless events.includes?(eid)
            end
            ts = safe_read_clock_locked("admission", batch_id)
            if ts
              # 若同批此前已有 admission 读钟失败，不以更晚事件的 ts 回填批次起点（防差值偏小）
              @admitted[batch_id] ||= ts unless @admission_missing.has_key?(batch_id)
              if eid = event_id
                @event_admissions << EventAdmission.new(@run_id, @scenario_id, eid, batch_id, ts, nil)
              end
            else
              reason = @failures.last?.try { |failure| "#{failure.code}: #{failure.message}" } || "admission_clock_failed"
              @admission_missing[batch_id] = reason
              if eid = event_id
                @event_admissions << EventAdmission.new(@run_id, @scenario_id, eid, batch_id, nil, reason)
              end
            end
          end
        end

        # dispatch 观测点：Queued→Running 迁移成功后调用（每次开启独立新 attempt）
        def record_dispatch(batch_id : String, cross_process : Bool = false) : Int32
          @mutex.synchronize do
            @has_cross_process = true if cross_process
            list = (@attempts[batch_id] ||= Array(AttemptState).new)
            next_attempt = list.size + 1
            ts = safe_read_clock_locked("dispatch", batch_id)
            reason = ts ? nil : (@failures.last?.try { |failure| "#{failure.code}: #{failure.message}" } || "dispatch_clock_failed")
            if ts && (admitted = @admitted[batch_id]?) && ts < admitted
              msg = "dispatch timestamp #{ts} preceded admission timestamp #{admitted} for #{batch_id}"
              @failures << SamplerFailure.new("clock_regression", "dispatch", msg)
              ts = nil
              reason = "clock_regression: #{msg}"
            end
            list << AttemptState.new(
              attempt: next_attempt,
              cross_process: cross_process || @clock_domain == CLOCK_DOMAIN_CROSS_PROCESS,
              dispatched_monotonic_ms: ts,
              missing_reason: reason
            )
            next_attempt
          end
        end

        # Running→Queued 回退观测点（恢复改判或 dispatch 交接失败）：关闭当前未完成
        # attempt 并保留其缺失原因，不阻塞后续重派开启新 attempt
        def record_requeue(batch_id : String, code : String = "requeue_recovery",
                           message : String = "requeued before settle") : Nil
          @mutex.synchronize do
            if active = active_attempt_locked(batch_id)
              active.outcome = "requeued"
              active.settled_monotonic_ms = nil
              active.missing_reason = "#{code}: #{message}"
              active.closed = true
            end
          end
        end

        # settle 观测点：Running→Done/Failed 收敛事务提交成功后调用
        def record_settle(batch_id : String, outcome : String = "done") : Nil
          @mutex.synchronize do
            list = (@attempts[batch_id] ||= Array(AttemptState).new)
            active = active_attempt_locked(batch_id)
            unless active
              @failures << SamplerFailure.new("settle_without_dispatch", "settle",
                "batch #{batch_id} settled without active dispatch attempt")
              active = AttemptState.new(
                attempt: list.size + 1,
                cross_process: @clock_domain == CLOCK_DOMAIN_CROSS_PROCESS,
                missing_reason: "settle_without_dispatch: no active dispatch attempt"
              )
              list << active
            end

            ts = safe_read_clock_locked("settle", batch_id)
            if ts
              dispatched = active.dispatched_monotonic_ms
              if dispatched && ts < dispatched
                msg = "settle timestamp #{ts} preceded dispatch timestamp #{dispatched} for #{batch_id}"
                @failures << SamplerFailure.new("clock_regression", "settle", msg)
                active.settled_monotonic_ms = nil
                active.missing_reason = "clock_regression: #{msg}"
              else
                active.settled_monotonic_ms = ts
              end
            else
              active.settled_monotonic_ms = nil
              active.missing_reason = @failures.last?.try { |failure| "#{failure.code}: #{failure.message}" } || "settle_clock_failed"
            end
            active.outcome = outcome
            active.closed = true
          end
        end

        # 显式失败登记：采样器或编排失败进 failures，绝不静默、绝不生成零延迟伪数据；
        # 若关联 batch_id 且存在在途 attempt，仅收口当前 attempt，不阻塞后续重试 attempt
        def record_failure(code : String, message : String, batch_id : String? = nil,
                           stage : String = "sampler") : Nil
          @mutex.synchronize do
            @failures << SamplerFailure.new(code, stage, message)
            return unless batch_id
            reason = "#{code}: #{message}"
            if active = active_attempt_locked(batch_id)
              active.missing_reason = reason
              active.outcome ||= "failed"
              active.closed = true
            else
              @admission_missing[batch_id] = reason
            end
          end
        end

        # 导出所有批次 × attempt 样本（同 batch 多次 attempt 分开保存，不覆盖合并）
        def stage_samples : Array(StageSample)
          @mutex.synchronize { stage_samples_locked }
        end

        # 对齐 M6.6-WP1 result-v1.schema.json 的 measurement 块投影（单次加锁一致快照）
        def measurement_projection : Hash(String, ::JSON::Any)
          @mutex.synchronize do
            samples = stage_samples_locked
            measured = has_valid_measurement_locked(samples)
            domain = effective_clock_domain_locked(measured)
            sampler_failures = @failures.map do |failure|
              ::JSON::Any.new({
                "code"    => ::JSON::Any.new(failure.code),
                "message" => ::JSON::Any.new(failure.message),
              })
            end
            {
              "clock_domain"            => ::JSON::Any.new(domain),
              "cross_process_merged"    => ::JSON::Any.new(false),
              "sample_retention_policy" => ::JSON::Any.new("keep_last_5"),
              "raw_samples_in_git"      => ::JSON::Any.new(false),
              "event_sample_count"      => ::JSON::Any.new(@event_admissions.size.to_i64),
              "sampler_failures"        => ::JSON::Any.new(sampler_failures),
            }
          end
        end

        # 摘要投影（供测试与 WP3/WP4 汇总消费；无同进程实测则 measured=false；单次加锁一致快照）
        def summary_projection : Hash(String, ::JSON::Any)
          @mutex.synchronize do
            samples = stage_samples_locked
            measured = has_valid_measurement_locked(samples)
            failure_json = @failures.map do |failure|
              ::JSON::Any.new({
                "code"    => ::JSON::Any.new(failure.code),
                "stage"   => ::JSON::Any.new(failure.stage),
                "message" => ::JSON::Any.new(failure.message),
              })
            end
            {
              "measured"             => ::JSON::Any.new(measured),
              "attempt_count"        => ::JSON::Any.new(samples.size.to_i64),
              "event_sample_count"   => ::JSON::Any.new(@event_admissions.size.to_i64),
              "clock_domain"         => ::JSON::Any.new(effective_clock_domain_locked(measured)),
              "cross_process_merged" => ::JSON::Any.new(false),
              "failures"             => ::JSON::Any.new(failure_json),
            }
          end
        end

        private def stage_samples_locked : Array(StageSample)
          out = Array(StageSample).new
          batch_ids = (@admitted.keys | @attempts.keys | @admission_missing.keys | @batch_events.keys).sort!
          batch_ids.each do |batch_id|
            events = (@batch_events[batch_id]? || Array(String).new).dup
            admitted = @admitted[batch_id]?
            adm_missing = @admission_missing[batch_id]?
            list = @attempts[batch_id]?
            if list && !list.empty?
              list.each do |att|
                domain = att.cross_process? ? CLOCK_DOMAIN_CROSS_PROCESS : @clock_domain
                out << StageSample.new(
                  run_id: @run_id,
                  scenario_id: @scenario_id,
                  batch_id: batch_id,
                  event_ids: events,
                  attempt: att.attempt,
                  clock_domain: domain,
                  cross_process: att.cross_process?,
                  admitted_monotonic_ms: admitted,
                  dispatched_monotonic_ms: att.dispatched_monotonic_ms,
                  settled_monotonic_ms: att.settled_monotonic_ms,
                  outcome: att.outcome,
                  missing_reason: att.missing_reason || adm_missing
                )
              end
            else
              out << StageSample.new(
                run_id: @run_id,
                scenario_id: @scenario_id,
                batch_id: batch_id,
                event_ids: events,
                attempt: 1,
                clock_domain: @clock_domain,
                cross_process: @clock_domain == CLOCK_DOMAIN_CROSS_PROCESS,
                admitted_monotonic_ms: admitted,
                dispatched_monotonic_ms: nil,
                settled_monotonic_ms: nil,
                outcome: nil,
                missing_reason: adm_missing
              )
            end
          end
          out
        end

        private def active_attempt_locked(batch_id : String) : AttemptState?
          list = @attempts[batch_id]?
          return unless list
          last = list.last?
          (last && !last.closed?) ? last : nil
        end

        private def has_valid_measurement_locked(samples : Array(StageSample)) : Bool
          samples.any? { |sample| !sample.cross_process && sample.exec_duration_ms }
        end

        private def effective_clock_domain_locked(measured : Bool) : String
          return CLOCK_DOMAIN_CROSS_PROCESS if @has_cross_process
          measured ? @clock_domain : CLOCK_DOMAIN_UNMEASURED
        end

        private def safe_read_clock_locked(stage : String, batch_id : String) : Float64?
          val = @clock.call
          unless val.finite?
            @failures << SamplerFailure.new("#{stage}_clock_invalid", stage,
              "monotonic clock returned non-finite value for #{batch_id}")
            return
          end
          val
        rescue ex
          @failures << SamplerFailure.new("#{stage}_clock_failed", stage,
            "monotonic clock read failed: #{ex.message}")
          nil
        end
      end
    end
  end
end
