require "../sessions/scheduling/envelope"

# 端到端基线运行期追踪器与确定性伪随机源（M6.6-WP4，#354）。
# 拆分自 e2e_harness.cr，承载并发峰值原子采样、settle 顺序、turn 阶段计时与排空唤醒信号。
module Sebas
  module Agents
    # 确定性 LCG 伪随机源（同 seed 跨平台恒同输出）
    class E2EDeterministicRng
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

    record PlannedE2EInjection,
      envelope : ::Sebas::Sessions::Scheduling::InputEnvelope,
      scheduled_offset_ms : Float64,
      session_idx : Int32

    record TurnTiming, started_ms : Float64, finished_ms : Float64, settled_ms : Float64

    # 端到端运行期共享观测态（每次 run_with_store 独立实例，互不串态）。
    # Crystal Atomic(T) 为值语义 struct，所有原子操作必须在类内直接作用于 @ivar。
    class E2ERunTracker
      @concurrent = Atomic(Int32).new(0)
      @max_concurrent = Atomic(Int32).new(0)
      @warmup_max_concurrent = Atomic(Int32).new(0)
      @settled_total = Atomic(Int64).new(0_i64)
      @provider_error_turns = Atomic(Int64).new(0_i64)
      @mutex = Mutex.new
      @dispatched_batches = Set(String).new
      @settle_order = Hash(String, Array(Int64)).new
      @turn_timings = Hash(String, TurnTiming).new
      @measured_settle_times = [] of Float64
      getter drain_channel = Channel(Nil).new(1)
      property? measuring : Bool = false

      def enter_turn : Nil
        now_c = @concurrent.add(1) + 1
        if @measuring
          loop do
            prev = @max_concurrent.get
            break if now_c <= prev
            _, ok = @max_concurrent.compare_and_set(prev, now_c)
            break if ok
          end
        else
          loop do
            prev = @warmup_max_concurrent.get
            break if now_c <= prev
            _, ok = @warmup_max_concurrent.compare_and_set(prev, now_c)
            break if ok
          end
        end
      end

      def leave_turn : Nil
        @concurrent.add(-1)
      end

      def signal_settled : Nil
        select
        when @drain_channel.send(nil)
        else
        end
      end

      def current_concurrent : Int32
        @concurrent.get
      end

      def settled_count : Int64
        @settled_total.get
      end

      def inc_provider_error_turns : Nil
        @provider_error_turns.add(1_i64)
      end

      def provider_error_count : Int64
        @provider_error_turns.get
      end

      def record_dispatch(batch_id : String) : Nil
        @mutex.synchronize { @dispatched_batches << batch_id }
      end

      def record_turn_settled(session_key : String, batch_id : String, first_seq : Int64?,
                              started_ms : Float64, finished_ms : Float64, settled_ms : Float64) : Nil
        @mutex.synchronize do
          if seq = first_seq
            (@settle_order[session_key] ||= Array(Int64).new) << seq
          end
          if @measuring
            @turn_timings[batch_id] = TurnTiming.new(started_ms, finished_ms, settled_ms)
            @measured_settle_times << settled_ms
          end
        end
        @settled_total.add(1_i64)
      end

      def snapshot_settle_order : Hash(String, Array(Int64))
        @mutex.synchronize do
          result = Hash(String, Array(Int64)).new
          @settle_order.each { |key, seqs| result[key] = seqs.dup }
          result
        end
      end

      def snapshot_dispatched : Set(String)
        @mutex.synchronize { @dispatched_batches.dup }
      end

      def snapshot_timings : Hash(String, TurnTiming)
        @mutex.synchronize { @turn_timings.dup }
      end

      def snapshot_measured_settle_times : Array(Float64)
        @mutex.synchronize { @measured_settle_times.dup }
      end

      def measured_peak_concurrency : Int32
        @max_concurrent.get
      end

      def overall_peak_concurrency : Int32
        Math.max(@max_concurrent.get, @warmup_max_concurrent.get)
      end
    end
  end
end
