require "json"
require "file_utils"
require "../../platform/store/store"
require "./registry"
require "./stage_clock"

# 持久 admission 突发基线 harness（M6.6-WP3，#353；契约 runtime-benchmark.md §4.1、§4.4、§6）。
#
# 职责边界：
# - 使用真实 Store（SQLite WAL）+ 真实 Registry / SessionScheduler + 真实 StageClock
#   （单进程同一单调时钟域）测量持久 admission 突发；
# - 空 dispatch callback（仅将 {session_key, batch_id} 推入本地排空队列，不调用 LLM
#   provider），使 SQLite 持久化与调度器成为主变量；
# - open-loop 注入：按独立日程（seed 确定性生成）向 Registry#admit 注入消息，不等待前一条
#   完成；负载生成段与 admission 段严格分开计时报告；
# - 结束后将全部已派发批次合法 settle 到终态（batch_done），绝不遗留人为 running 批次；
# - 确定性 SQLite 对账查询：核验输入/批次/成员一致、零遗留 running/pending、同 event_id
#   重投不新增成员、拒绝不执行、无跨会话串扰；任何违背使 correctness_passed = false。
module Sebas
  module Sessions
    module Scheduling
      # 可复现突发配置（对齐 bench/schema/run-config-v1.schema.json）
      record BurstConfig,
        run_id : String,
        scenario_id : String = "admission-burst",
        seed : Int64 = 42_i64,
        sessions : Int32 = 10,
        active_sessions : Int32 = 10,
        burst_size : Int32 = 100,
        message_bytes : Int32 = 256,
        injection_window_ms : Int64 = 0_i64,
        distribution : String = "uniform_burst",
        max_pending_batches : Int64 = 64_i64,
        max_pending_bytes : Int64 = 1_048_576_i64,
        max_batch_bytes : Int64 = 65_536_i64,
        duplicate_probe_count : Int32 = 0,
        expect_capacity_rejections : Bool = false,
        drain_timeout_ms : Int64 = 15_000_i64 do
        def validate! : Nil
          raise ArgumentError.new("run_id 不能为空") if run_id.strip.empty?
          raise ArgumentError.new("scenario_id 不能为空") if scenario_id.strip.empty?
          raise ArgumentError.new("sessions 必须为正整数") unless sessions > 0
          raise ArgumentError.new("active_sessions 须在 1..sessions 范围内") unless active_sessions >= 1 && active_sessions <= sessions
          raise ArgumentError.new("burst_size 必须为正整数") unless burst_size > 0
          validate_limits!
          unless {"uniform_burst", "hot_session"}.includes?(distribution)
            raise ArgumentError.new("不支持的 distribution=#{distribution}（仅支持 uniform_burst / hot_session）")
          end
        end

        private def validate_limits! : Nil
          raise ArgumentError.new("message_bytes 必须为非负整数") if message_bytes < 0
          raise ArgumentError.new("injection_window_ms 必须为非负整数") if injection_window_ms < 0
          raise ArgumentError.new("max_pending_batches 必须为正整数") unless max_pending_batches > 0
          raise ArgumentError.new("max_pending_bytes 必须为正整数") unless max_pending_bytes > 0
          raise ArgumentError.new("duplicate_probe_count 必须为非负整数") if duplicate_probe_count < 0
        end
      end

      # 单条逐事件匿名采样记录（供固定基准机仓库外 events.jsonl 落盘，不含真实用户消息内容）
      record BurstEventSample,
        run_id : String,
        scenario_id : String,
        event_id : String,
        session_key : String,
        batch_id : String,
        attempt : Int32,
        receipt_status : String,
        queue_position : Int32?,
        scheduled_offset_ms : Float64,
        admitted_monotonic_ms : Float64?,
        dispatched_monotonic_ms : Float64?,
        settled_monotonic_ms : Float64?,
        admission_latency_ms : Float64,
        end_to_end_ms : Float64? do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "run_id", run_id
            json.field "scenario_id", scenario_id
            json.field "event_id", event_id
            json.field "session_key", session_key
            json.field "batch_id", batch_id
            json.field "attempt", attempt
            json.field "receipt_status", receipt_status
            json.field "queue_position", queue_position
            json.field "scheduled_offset_ms", scheduled_offset_ms
            json.field "admitted_monotonic_ms", admitted_monotonic_ms
            json.field "dispatched_monotonic_ms", dispatched_monotonic_ms
            json.field "settled_monotonic_ms", settled_monotonic_ms
            json.field "admission_latency_ms", admission_latency_ms
            json.field "end_to_end_ms", end_to_end_ms
          end
        end
      end

      # 分位延迟（严格单调非降，无实测则全 nil）
      record LatencyPercentiles,
        p50 : Float64?,
        p95 : Float64?,
        p99 : Float64?,
        max : Float64? do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "p50", p50
            json.field "p95", p95
            json.field "p99", p99
            json.field "max", max
          end
        end
      end

      # 正确性失败项（对齐 bench/schema/result-v1.schema.json failures 元素）
      record BurstFailure,
        code : String,
        stage : String,
        message : String,
        count : Int64? = nil do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "code", code
            json.field "stage", stage
            json.field "message", message
            if cnt = count
              json.field "count", cnt
            end
          end
        end
      end

      # 确定性 SQLite 对账结果（§6 正确性门槛实据）
      record ReconciliationReport,
        db_inputs_total : Int64,
        db_inputs_done : Int64,
        db_batches_total : Int64,
        db_batches_done : Int64,
        db_batches_running : Int64,
        db_batches_pending : Int64,
        db_batches_with_stage_clocks : Int64,
        db_members_total : Int64,
        orphan_empty_batches : Int64,
        cross_session_mismatches : Int64,
        rejected_executed_count : Int64,
        duplicate_probes_sent : Int32,
        duplicate_probes_matched : Int32,
        passed : Bool do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "db_inputs_total", db_inputs_total
            json.field "db_inputs_done", db_inputs_done
            json.field "db_batches_total", db_batches_total
            json.field "db_batches_done", db_batches_done
            json.field "db_batches_running", db_batches_running
            json.field "db_batches_pending", db_batches_pending
            json.field "db_batches_with_stage_clocks", db_batches_with_stage_clocks
            json.field "db_members_total", db_members_total
            json.field "orphan_empty_batches", orphan_empty_batches
            json.field "cross_session_mismatches", cross_session_mismatches
            json.field "rejected_executed_count", rejected_executed_count
            json.field "duplicate_probes_sent", duplicate_probes_sent
            json.field "duplicate_probes_matched", duplicate_probes_matched
            json.field "passed", passed
          end
        end
      end

      # 单次持久 admission 突发基线运行产出（分报告负载生成段与 admission/排空段）
      record AdmissionBurstResult,
        run_id : String,
        scenario_id : String,
        measured : Bool,
        correctness_passed : Bool,
        generation_duration_ms : Float64,
        admission_duration_ms : Float64,
        admission_throughput_msg_per_sec : Float64?,
        drain_time_ms : Float64,
        throughput_msg_per_sec : Float64?,
        admitted : Int64,
        completed : Int64,
        rejected : Int64,
        duplicates : Int64,
        errors : Int64,
        deepest_queue_depth : Int32,
        per_session_deepest_queue : Hash(String, Int32),
        per_session_rejections : Hash(String, Int64),
        admission_latency_ms : LatencyPercentiles,
        end_to_end_latency_ms : LatencyPercentiles,
        reconciliation : ReconciliationReport,
        measurement : Hash(String, ::JSON::Any),
        failures : Array(BurstFailure),
        event_samples : Array(BurstEventSample) do
        # 对齐 result-v1.schema.json 的 summary 块
        def summary_hash : Hash(String, ::JSON::Any)
          {
            "measured"               => ::JSON::Any.new(measured),
            "correctness_passed"     => ::JSON::Any.new(correctness_passed),
            "admitted"               => ::JSON::Any.new(admitted),
            "completed"              => ::JSON::Any.new(completed),
            "rejected"               => ::JSON::Any.new(rejected),
            "errors"                 => ::JSON::Any.new(errors),
            "drain_time_ms"          => ::JSON::Any.new(drain_time_ms),
            "throughput_msg_per_sec" => throughput_msg_per_sec ? ::JSON::Any.new(throughput_msg_per_sec.as(Float64)) : ::JSON::Any.new(nil),
            "latency_ms"             => ::JSON.parse(end_to_end_latency_ms.to_json),
          }
        end

        # 导出逐事件 JSONL（每行一条 JSON，供仓库外 artifacts 目录原子落盘）
        def events_jsonl : String
          String.build do |io|
            event_samples.each do |sample|
              sample.to_json(io)
              io << '\n'
            end
          end
        end

        # 完整机器可读输出（含 result-v1 所需块 + 负载生成/admission 分段 + 对账明细）
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "run_id", run_id
            json.field "scenario_id", scenario_id
            json.field "measurement", measurement
            json.field "summary", summary_hash
            json.field "failures", failures
            json.field "phases" do
              json.object do
                json.field "generation_duration_ms", generation_duration_ms
                json.field "admission_duration_ms", admission_duration_ms
                json.field "admission_throughput_msg_per_sec", admission_throughput_msg_per_sec
                json.field "drain_time_ms", drain_time_ms
                json.field "duplicates", duplicates
                json.field "deepest_queue_depth", deepest_queue_depth
                json.field "per_session_deepest_queue", per_session_deepest_queue
                json.field "per_session_rejections", per_session_rejections
                json.field "admission_latency_ms", admission_latency_ms
              end
            end
            json.field "reconciliation", reconciliation
          end
        end
      end

      # 确定性 LCG 伪随机源（同 seed 跨平台恒同输出，供场景复现）
      private class DeterministicRng
        @state : UInt64

        def initialize(seed : Int64)
          @state = seed.to_u64! &* 6364136223846793005_u64 &+ 1442695040888963407_u64
        end

        def next_u64 : UInt64
          @state = @state &* 6364136223846793005_u64 &+ 1442695040888963407_u64
          @state
        end

        def rand_int(bound : Int32) : Int32
          return 0 if bound <= 1
          ((next_u64 >> 16) % bound.to_u64).to_i32
        end
      end

      # 预生成待注入项（负载生成段产物）
      private record PlannedInjection,
        envelope : InputEnvelope,
        scheduled_offset_ms : Float64

      # 持久 admission 突发基线执行器
      class AdmissionBurstHarness
        # 注入单调时钟（默认真实 Time.instant 相对毫秒，测试可注入确定性步进钟）
        @monotonic_ms : (-> Float64)
        @sleep_fn : (Time::Span -> Nil)

        def initialize(monotonic_ms : (-> Float64)? = nil,
                       sleep_fn : (Time::Span -> Nil)? = nil)
          @monotonic_ms = monotonic_ms || StageClock.default_clock
          @sleep_fn = sleep_fn || ->(span : Time::Span) { ::sleep(span) }
        end

        # 在给定 SQLite 数据库路径执行完整一次持久 admission 突发基线（自动隔离建库并关库）
        def run(config : BurstConfig, db_path : Path,
                extra_post_inject_hook : (::Sebas::Platform::Store::Store, Registry -> Nil)? = nil) : AdmissionBurstResult
          config.validate!
          FileUtils.rm_rf(db_path.dirname) if File.exists?(db_path)
          Dir.mkdir_p(db_path.dirname)
          store = ::Sebas::Platform::Store::Store.new(db_path)
          begin
            run_with_store(config, store, extra_post_inject_hook)
          ensure
            store.close
          end
        end

        # 使用已有 Store 执行（供 spec 注入故障验证失败门槛）
        def run_with_store(config : BurstConfig, store : ::Sebas::Platform::Store::Store,
                           extra_post_inject_hook : (::Sebas::Platform::Store::Store, Registry -> Nil)? = nil) : AdmissionBurstResult
          config.validate!

          # 阶段 1：负载生成段（与 admission 段严格分离计时）
          gen_start = @monotonic_ms.call
          planned = generate_workload(config)
          gen_end = @monotonic_ms.call
          generation_duration_ms = non_negative_diff(gen_start, gen_end)

          # 装配真实 Registry + StageClock + 空 dispatch callback（入排空队列，不调 LLM）
          stage_clock = StageClock.new(config.run_id, config.scenario_id, clock: @monotonic_ms)
          registry = Registry.new(store)
          registry.stage_clock = stage_clock

          dispatch_queue = Deque(Tuple(String, String)).new
          dispatched_batches = Set(String).new
          dispatch_mutex = Mutex.new

          registry.dispatch_handler = ->(session_key : String, payload : String) do
            batch_id = ::JSON.parse(payload)["batch_id"].as_s
            dispatch_mutex.synchronize do
              dispatched_batches << batch_id
              dispatch_queue.push({session_key, batch_id})
            end
            nil
          end

          # 阶段 2：open-loop 注入段（按独立日程持续注入，不等前一条完成）
          admitted_ids = [] of String
          rejected_ids = Set(String).new
          per_session_deepest = Hash(String, Int32).new(0)
          per_session_rejections = Hash(String, Int64).new(0_i64)
          receipts = Array(Tuple(PlannedInjection, AdmissionReceipt, Float64)).new(planned.size)
          deepest_queue_depth = 0

          admit_start = @monotonic_ms.call
          planned.each do |item|
            wait_for_open_loop_slot(admit_start, item.scheduled_offset_ms)
            t_before = @monotonic_ms.call
            receipt = registry.admit(item.envelope)
            t_after = @monotonic_ms.call
            admit_lat = non_negative_diff(t_before, t_after)
            receipts << {item, receipt, admit_lat}

            session_key = item.envelope.session_key
            case receipt.status
            when "accepted"
              admitted_ids << item.envelope.event_id
              depth = (receipt.queue_position || 0) + 1
              per_session_deepest[session_key] = depth if depth > per_session_deepest[session_key]
              deepest_queue_depth = depth if depth > deepest_queue_depth
            when "rejected"
              rejected_ids << item.envelope.event_id
              per_session_rejections[session_key] = per_session_rejections[session_key] + 1_i64
            end

            # 若不要求测试容量上限堆积，在注入间隙顺带泵出已完成的一步以保持真实并发排空
            unless config.expect_capacity_rejections
              drain_one_dispatched(registry, dispatch_queue, dispatch_mutex)
            end
          end
          admit_end = @monotonic_ms.call
          admission_duration_ms = non_negative_diff(admit_start, admit_end)

          # 可选重复投递探测（验收②：同 event_id 重投必须返回 duplicate 且不新增成员）
          dup_sent, dup_matched = run_duplicate_probes(registry, planned, admitted_ids, config.duplicate_probe_count)

          # 阶段 3：排空并合法 settle 全部已派发批次（从最后一条注入完毕计 drain_time_ms）
          drain_start = @monotonic_ms.call
          drain_timed_out = drain_all_dispatched(registry, dispatch_queue, dispatch_mutex, config.drain_timeout_ms)
          extra_post_inject_hook.try(&.call(store, registry))
          drain_end = @monotonic_ms.call
          drain_time_ms = non_negative_diff(drain_start, drain_end)

          # 阶段 4：构建逐事件样本、分位延迟与确定性 SQLite 对账
          samples_by_batch = stage_clock.stage_samples.each_with_object({} of String => StageSample) do |sample, map|
            map[sample.batch_id] = sample
          end
          event_samples = build_event_samples(config, receipts, samples_by_batch)

          failures = collect_sampler_failures(stage_clock)
          if drain_timed_out
            failures << BurstFailure.new("drain_timeout", "drain",
              "排空超时（超过 #{config.drain_timeout_ms}ms 仍有未决批次）")
          end

          # 对账正确性只看对账阶段新增的失败（采样器/排空故障已单独计入 failures），
          # correctness_passed 仍以全部 failures 为准
          reconcile_failures_before = failures.size
          reconcile = reconcile_database(
            store, config, admitted_ids, rejected_ids, dispatched_batches,
            dup_sent, dup_matched, failures, reconcile_failures_before
          )
          reconciliation_passed = failures.size == reconcile_failures_before

          admitted_count = admitted_ids.size.to_i64
          rejected_count = rejected_ids.size.to_i64
          completed_count = reconcile.db_inputs_done
          admit_lats = event_samples.select(&.receipt_status.==("accepted")).map(&.admission_latency_ms)
          e2e_lats = event_samples.compact_map(&.end_to_end_ms)

          admit_pct = compute_percentiles(admit_lats)
          e2e_pct = compute_percentiles(e2e_lats)
          measured = !e2e_lats.empty? && stage_clock.failures.empty?
          correctness_passed = reconciliation_passed && failures.empty?

          total_exec_ms = admission_duration_ms + drain_time_ms
          admit_tp = admission_duration_ms > 0.0 ? (admitted_count.to_f64 / (admission_duration_ms / 1000.0)) : nil
          comp_tp = total_exec_ms > 0.0 ? (completed_count.to_f64 / (total_exec_ms / 1000.0)) : nil

          AdmissionBurstResult.new(
            run_id: config.run_id,
            scenario_id: config.scenario_id,
            measured: measured,
            correctness_passed: correctness_passed,
            generation_duration_ms: round_ms(generation_duration_ms),
            admission_duration_ms: round_ms(admission_duration_ms),
            admission_throughput_msg_per_sec: admit_tp.try { |val| round_ms(val) },
            drain_time_ms: round_ms(drain_time_ms),
            throughput_msg_per_sec: comp_tp.try { |val| round_ms(val) },
            admitted: admitted_count,
            completed: completed_count,
            rejected: rejected_count,
            duplicates: dup_matched.to_i64,
            errors: failures.size.to_i64,
            deepest_queue_depth: deepest_queue_depth,
            per_session_deepest_queue: per_session_deepest,
            per_session_rejections: per_session_rejections,
            admission_latency_ms: admit_pct,
            end_to_end_latency_ms: e2e_pct,
            reconciliation: reconcile,
            measurement: stage_clock.measurement_projection,
            failures: failures,
            event_samples: event_samples
          )
        end

        # ---- 负载生成（独立段，确定性 seed）----

        private def generate_workload(config : BurstConfig) : Array(PlannedInjection)
          rng = DeterministicRng.new(config.seed)
          policy = PolicySnapshot.new(
            "queue", 0_i64, 0_i64, 1_i64, config.max_batch_bytes,
            false, "session", 1_i64, config.max_pending_batches, config.max_pending_bytes,
            false, 300_i64, 16_i64, 30_000_i64
          )
          payload_body = "x" * config.message_bytes
          session_keys = Array.new(config.active_sessions) { |idx| "agent:bench:acc0:local:sess-#{idx}" }

          planned = Array(PlannedInjection).new(config.burst_size)
          config.burst_size.times do |idx|
            session_key = pick_session(config, session_keys, idx, rng)
            offset_ms = if config.injection_window_ms > 0 && config.burst_size > 1
                          (config.injection_window_ms.to_f64 * idx.to_f64) / (config.burst_size - 1).to_f64
                        else
                          0.0
                        end
            env = InputEnvelope.new(
              event_id: "#{config.run_id}:evt:#{idx}",
              session_key: session_key,
              source: "bench",
              sender: "bench-driver",
              received_seq: 0_i64,
              received_at: "2026-12-03T00:00:00Z",
              source_occurred_at: nil,
              payload: payload_body,
              policy_snapshot: policy
            )
            planned << PlannedInjection.new(env, offset_ms)
          end
          planned
        end

        private def pick_session(config : BurstConfig, keys : Array(String), idx : Int32, rng : DeterministicRng) : String
          if config.distribution == "hot_session" && keys.size > 1
            # 80% 流量落热点会话 0，20% 均匀落其余会话（公平性/热点测量用）
            return keys[0] if rng.rand_int(10) < 8
            return keys[1 + rng.rand_int(keys.size - 1)]
          end
          keys[idx % keys.size]
        end

        private def wait_for_open_loop_slot(start_ms : Float64, offset_ms : Float64) : Nil
          return if offset_ms <= 0.0
          elapsed = @monotonic_ms.call - start_ms
          remaining = offset_ms - elapsed
          @sleep_fn.call(remaining.milliseconds) if remaining > 0.5
        end

        private def drain_one_dispatched(registry : Registry,
                                         queue : Deque(Tuple(String, String)),
                                         mutex : Mutex) : Bool
          item = mutex.synchronize { queue.shift? }
          return false if item.nil?
          registry.batch_done(item[0], item[1])
          true
        end

        private def drain_all_dispatched(registry : Registry,
                                         queue : Deque(Tuple(String, String)),
                                         mutex : Mutex,
                                         timeout_ms : Int64) : Bool
          deadline = @monotonic_ms.call + timeout_ms.to_f64
          loop do
            item = mutex.synchronize { queue.shift? }
            # 队列已空 = 全部排空完成，绝不误报超时
            return false if item.nil?
            registry.batch_done(item[0], item[1])
            # 仅在仍有未决批次且已越过 deadline 时才报排空超时
            if @monotonic_ms.call > deadline && !mutex.synchronize { queue.empty? }
              return true
            end
          end
          false
        end

        private def run_duplicate_probes(registry : Registry,
                                         planned : Array(PlannedInjection),
                                         admitted_ids : Array(String),
                                         probe_count : Int32) : Tuple(Int32, Int32)
          return {0, 0} if probe_count <= 0 || admitted_ids.empty?
          by_id = planned.each_with_object({} of String => InputEnvelope) { |item, map| map[item.envelope.event_id] = item.envelope }
          sent = 0
          matched = 0
          actual = Math.min(probe_count, admitted_ids.size)
          actual.times do |idx|
            if env = by_id[admitted_ids[idx]]?
              sent += 1
              receipt = registry.admit(env)
              matched += 1 if receipt.status == "duplicate"
            end
          end
          {sent, matched}
        end

        private def build_event_samples(config : BurstConfig,
                                        receipts : Array(Tuple(PlannedInjection, AdmissionReceipt, Float64)),
                                        samples_by_batch : Hash(String, StageSample)) : Array(BurstEventSample)
          receipts.map do |item, receipt, admit_lat|
            stage = receipt.batch_id.empty? ? nil : samples_by_batch[receipt.batch_id]?
            BurstEventSample.new(
              run_id: config.run_id,
              scenario_id: config.scenario_id,
              event_id: item.envelope.event_id,
              session_key: item.envelope.session_key,
              batch_id: receipt.batch_id,
              attempt: stage.try(&.attempt) || 0,
              receipt_status: receipt.status,
              queue_position: receipt.queue_position,
              scheduled_offset_ms: round_ms(item.scheduled_offset_ms),
              admitted_monotonic_ms: stage.try(&.admitted_monotonic_ms).try { |val| round_ms(val) },
              dispatched_monotonic_ms: stage.try(&.dispatched_monotonic_ms).try { |val| round_ms(val) },
              settled_monotonic_ms: stage.try(&.settled_monotonic_ms).try { |val| round_ms(val) },
              admission_latency_ms: round_ms(admit_lat),
              end_to_end_ms: stage.try(&.end_to_end_ms).try { |val| round_ms(val) }
            )
          end
        end

        private def collect_sampler_failures(clock : StageClock) : Array(BurstFailure)
          clock.failures.map do |failure|
            BurstFailure.new(failure.code, failure.stage, failure.message)
          end
        end

        # ---- 确定性 SQLite 对账查询（§6 正确性门槛：任何违背均判失败）----

        private def reconcile_database(store : ::Sebas::Platform::Store::Store,
                                       config : BurstConfig,
                                       admitted_ids : Array(String),
                                       rejected_ids : Set(String),
                                       dispatched_batches : Set(String),
                                       dup_sent : Int32,
                                       dup_matched : Int32,
                                       failures : Array(BurstFailure),
                                       failures_before_count : Int32) : ReconciliationReport
          db = store.db
          db_inputs_total = db.query_one("SELECT COUNT(*) FROM session_inputs", as: Int64)
          db_inputs_done = db.query_one("SELECT COUNT(*) FROM session_inputs WHERE status = 'done'", as: Int64)
          db_batches_total = db.query_one("SELECT COUNT(*) FROM session_batches", as: Int64)
          db_batches_done = db.query_one("SELECT COUNT(*) FROM session_batches WHERE status = 'done'", as: Int64)
          db_batches_running = db.query_one("SELECT COUNT(*) FROM session_batches WHERE status = 'running'", as: Int64)
          db_batches_pending = db.query_one(
            "SELECT COUNT(*) FROM session_batches WHERE status IN ('collecting', 'sealed', 'queued')", as: Int64
          )
          db_batches_with_clocks = db.query_one(
            "SELECT COUNT(*) FROM session_batches WHERE status = 'done' AND dispatched_at IS NOT NULL AND settled_at IS NOT NULL",
            as: Int64
          )
          db_members_total = db.query_one("SELECT COUNT(*) FROM session_batch_members", as: Int64)
          orphan_empty = db.query_one(
            "SELECT COUNT(*) FROM session_batches b WHERE NOT EXISTS " \
            "(SELECT 1 FROM session_batch_members m WHERE m.batch_id = b.batch_id)", as: Int64
          )
          cross_session = db.query_one(
            "SELECT COUNT(*) FROM session_batch_members m " \
            "JOIN session_inputs i ON i.event_id = m.event_id " \
            "JOIN session_batches b ON b.batch_id = m.batch_id " \
            "WHERE i.session_key != b.session_key", as: Int64
          )
          rejected_exec = count_rejected_executed(db, rejected_ids, dispatched_batches)

          check_reconciliation_invariants(
            config, admitted_ids.size.to_i64, rejected_ids.size.to_i64,
            db_inputs_total, db_inputs_done, db_batches_total, db_batches_done,
            db_batches_running, db_batches_pending, db_batches_with_clocks,
            db_members_total, orphan_empty, cross_session, rejected_exec,
            dup_sent, dup_matched, failures
          )

          ReconciliationReport.new(
            db_inputs_total: db_inputs_total,
            db_inputs_done: db_inputs_done,
            db_batches_total: db_batches_total,
            db_batches_done: db_batches_done,
            db_batches_running: db_batches_running,
            db_batches_pending: db_batches_pending,
            db_batches_with_stage_clocks: db_batches_with_clocks,
            db_members_total: db_members_total,
            orphan_empty_batches: orphan_empty,
            cross_session_mismatches: cross_session,
            rejected_executed_count: rejected_exec,
            duplicate_probes_sent: dup_sent,
            duplicate_probes_matched: dup_matched,
            passed: failures.size == failures_before_count
          )
        end

        private def count_rejected_executed(db : ::DB::Database,
                                            rejected_ids : Set(String),
                                            dispatched_batches : Set(String)) : Int64
          count = 0_i64
          rejected_ids.each do |event_id|
            persisted = db.query_one("SELECT COUNT(*) FROM session_inputs WHERE event_id = ?", event_id, as: Int64)
            batch_id = db.query_one?("SELECT batch_id FROM session_batch_members WHERE event_id = ?", event_id, as: String)
            if persisted > 0 || (batch_id && dispatched_batches.includes?(batch_id))
              count += 1_i64
            end
          end
          count
        end

        private def check_reconciliation_invariants(config : BurstConfig,
                                                    admitted : Int64, rejected : Int64,
                                                    db_inputs_total : Int64, db_inputs_done : Int64,
                                                    db_batches_total : Int64, db_batches_done : Int64,
                                                    db_batches_running : Int64, db_batches_pending : Int64,
                                                    db_batches_with_clocks : Int64,
                                                    db_members_total : Int64, orphan_empty : Int64,
                                                    cross_session : Int64, rejected_exec : Int64,
                                                    dup_sent : Int32, dup_matched : Int32,
                                                    failures : Array(BurstFailure)) : Nil
          if admitted + rejected != config.burst_size.to_i64
            failures << BurstFailure.new("accounting_mismatch", "reconcile",
              "admitted(#{admitted}) + rejected(#{rejected}) != burst_size(#{config.burst_size})")
          end
          if !config.expect_capacity_rejections && rejected > 0
            failures << BurstFailure.new("unexpected_rejection", "admission",
              "非容量压测场景出现意外拒绝：#{rejected} 条", rejected)
          end
          if db_inputs_total != admitted
            failures << BurstFailure.new("input_count_mismatch", "reconcile",
              "session_inputs 行数(#{db_inputs_total}) != admitted(#{admitted})")
          end
          if db_members_total != admitted
            failures << BurstFailure.new("member_count_mismatch", "reconcile",
              "session_batch_members 行数(#{db_members_total}) != admitted(#{admitted})")
          end
          if db_inputs_done != admitted
            failures << BurstFailure.new("unfinished_inputs", "reconcile",
              "未全部收敛 done 的输入：done=#{db_inputs_done} / admitted=#{admitted}")
          end
          check_batch_and_isolation_invariants(
            db_batches_total, db_batches_done, db_batches_running, db_batches_pending,
            db_batches_with_clocks, orphan_empty, cross_session, rejected_exec,
            dup_sent, dup_matched, failures
          )
        end

        private def check_batch_and_isolation_invariants(db_batches_total : Int64, db_batches_done : Int64,
                                                         db_batches_running : Int64, db_batches_pending : Int64,
                                                         db_batches_with_clocks : Int64,
                                                         orphan_empty : Int64, cross_session : Int64,
                                                         rejected_exec : Int64, dup_sent : Int32,
                                                         dup_matched : Int32,
                                                         failures : Array(BurstFailure)) : Nil
          if db_batches_running > 0
            failures << BurstFailure.new("lingering_running_batches", "reconcile",
              "存在遗留 running 批次（禁止以人为 running 充当完成）：#{db_batches_running}", db_batches_running)
          end
          if db_batches_pending > 0
            failures << BurstFailure.new("undrained_pending_batches", "reconcile",
              "注入停止后仍有未排空批次：#{db_batches_pending}", db_batches_pending)
          end
          if db_batches_done != db_batches_total
            failures << BurstFailure.new("unsettled_batches", "reconcile",
              "批次未全部合法 settle 为 done：done=#{db_batches_done} / total=#{db_batches_total}")
          end
          if db_batches_with_clocks != db_batches_done
            failures << BurstFailure.new("missing_stage_wall_clocks", "reconcile",
              "已完成批次缺少 dispatched_at/settled_at 阶段墙钟：#{db_batches_with_clocks}/#{db_batches_done}")
          end
          if orphan_empty > 0
            failures << BurstFailure.new("orphan_empty_batches", "reconcile",
              "发现无成员的孤儿空批：#{orphan_empty}", orphan_empty)
          end
          if cross_session > 0
            failures << BurstFailure.new("cross_session_crosstalk", "reconcile",
              "发现跨会话串扰成员：#{cross_session}", cross_session)
          end
          if rejected_exec > 0
            failures << BurstFailure.new("rejected_event_executed", "reconcile",
              "被拒绝事件仍被落库或派发执行：#{rejected_exec}", rejected_exec)
          end
          if dup_sent > 0 && dup_matched != dup_sent
            failures << BurstFailure.new("duplicate_not_deduped", "admission",
              "同 event_id 重投未全部返回 duplicate：#{dup_matched}/#{dup_sent}")
          end
        end

        private def compute_percentiles(values : Array(Float64)) : LatencyPercentiles
          return LatencyPercentiles.new(nil, nil, nil, nil) if values.empty?
          sorted = values.sort
          LatencyPercentiles.new(
            p50: round_ms(nearest_rank(sorted, 0.50)),
            p95: round_ms(nearest_rank(sorted, 0.95)),
            p99: round_ms(nearest_rank(sorted, 0.99)),
            max: round_ms(sorted.last)
          )
        end

        private def nearest_rank(sorted : Array(Float64), quantile : Float64) : Float64
          idx = (quantile * sorted.size).ceil.to_i - 1
          idx = 0 if idx < 0
          idx = sorted.size - 1 if idx >= sorted.size
          sorted[idx]
        end

        private def non_negative_diff(start_ms : Float64, end_ms : Float64) : Float64
          diff = end_ms - start_ms
          diff >= 0.0 ? diff : 0.0
        end

        private def round_ms(val : Float64) : Float64
          (val * 1000.0).round / 1000.0
        end
      end
    end
  end
end
