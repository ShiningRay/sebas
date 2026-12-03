require "json"
require "../../src/platform/store/store"
require "../../src/channels/base"
require "../../src/channels/registry"
require "../../src/tools/registry"
require "../../src/tools/executor"
require "../../src/agents/pool"
require "../../src/sessions/scheduling/envelope"
require "./recovery_types"
require "./recovery_reconciler"

# 崩溃恢复阶段 A 造数器与跨进程外部投递计数适配器（M6.6-WP5，#355）。
# 拆分自 recovery_harness.cr，负责确定性构造历史已完成批次、5 类未完成批次与中断任务，
# 并经真实 MessageSendTool + CountingChannelAdapter 写跨进程 deliveries.jsonl 台账。
module Sebas
  module Bench
    module Recovery
      # 跨进程外部投递计数适配器：每次真实 send 追加一条 JSONL 至 deliveries.jsonl 并 flush
      class CountingChannelAdapter < ::Sebas::Channels::ChannelAdapter
        @seq = Atomic(Int64).new(0_i64)
        @mutex = Mutex.new

        def initialize(@deliveries_path : Path, @phase : String,
                       channel_type : String = "bench", account_id : String = "acc0")
          super(channel_type, account_id)
        end

        def start : Nil
        end

        def stop : Nil
        end

        def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
          event_id = extract_event_id(content, idempotency_key)
          seq = @seq.add(1_i64) + 1_i64
          msg_id = "#{@phase}-msg-#{seq}"
          entry = DeliveryEntry.new(event_id, @phase, msg_id)
          @mutex.synchronize do
            File.open(@deliveries_path, "a") do |io|
              io.puts(entry.to_json)
              io.flush
            end
          end
          ::Sebas::Channels::SendResult.success(msg_id)
        end

        private def extract_event_id(content : String, idempotency_key : String?) : String
          if match = content.match(/\Aevt:([^|]+)\|/)
            return match[1]
          end
          if key = idempotency_key
            return key.sub(/\Asend:[^:]+:/, "")
          end
          "unknown"
        end
      end

      module Seeder
        extend self

        def build_executor(deliveries_path : Path, phase : String) : ::Sebas::Tools::Executor
          channels = ::Sebas::Channels::Registry.new
          channels.register(CountingChannelAdapter.new(deliveries_path, phase))
          tools = ::Sebas::Tools::Registry.new
          tools.register(::Sebas::Tools::MessageSendTool.new(channels))
          ::Sebas::Tools::Executor.new(tools, channels)
        end

        def send_via_tool(store : ::Sebas::Platform::Store::Store,
                          executor : ::Sebas::Tools::Executor,
                          session_key : String, event_id : String,
                          content : String) : ::Sebas::Tools::ToolResult
          args = JSON.parse({
            "channel"         => "bench",
            "account"         => "acc0",
            "peer"            => session_key,
            "content"         => content,
            "idempotency_key" => "send:acc0:#{event_id}",
          }.to_json)
          ctx = ::Sebas::Tools::ToolContext.new(session_key, "", event_id, store, nil, nil, false, "deny", nil)
          executor.run("message.send", args, ctx)
        end

        def session_key_for(idx : Int32) : String
          ::Sebas::Agents.session_key("bench", "acc0", "local", "rec-sess-#{idx}")
        end

        def seed_all(config : RecoveryConfig,
                     store : ::Sebas::Platform::Store::Store,
                     deliveries_path : Path,
                     monotonic_ms : (-> Float64)) : CrashManifest
          seed_start = monotonic_ms.call
          executor = build_executor(deliveries_path, "pre_crash")
          body = anonymous_body(config.message_bytes)
          queue_policy = build_policy("queue")
          debounce_policy = build_policy("debounce")

          completed_map, completed_events = seed_completed_history(config, store, executor, queue_policy, body)
          lost_cb_batches, lost_cb_events = seed_running_lost_cb(config, store, executor, queue_policy, body)
          disp_done_batches, disp_done_events, disp_unk_batches, disp_unk_events = seed_running_dispatched(
            config, store, executor, queue_policy, body
          )
          not_started_batches, not_started_events = seed_running_not_started(config, store, queue_policy, body)
          queued_batches, queued_events = seed_unfinished_queued(config, store, queue_policy, body)
          collecting_batches, collecting_events = seed_unfinished_collecting(config, store, debounce_policy, body)
          task_ids = seed_unfinished_tasks(config, store)

          seed_end = monotonic_ms.call
          CrashManifest.new(
            run_id: config.run_id,
            seed: config.seed,
            seed_duration_ms: Reconciler.round3(Reconciler.pos_diff(seed_start, seed_end)),
            completed_history_batches: completed_map,
            completed_history_events: completed_events,
            queued_batches: queued_batches,
            queued_events: queued_events,
            collecting_batches: collecting_batches,
            collecting_events: collecting_events,
            running_not_started_batches: not_started_batches,
            running_not_started_events: not_started_events,
            running_lost_cb_batches: lost_cb_batches,
            running_lost_cb_events: lost_cb_events,
            running_dispatched_done_batches: disp_done_batches,
            running_dispatched_done_events: disp_done_events,
            running_dispatched_unknown_batches: disp_unk_batches,
            running_dispatched_unknown_events: disp_unk_events,
            unfinished_task_ids: task_ids
          )
        end

        private def seed_completed_history(config : RecoveryConfig,
                                           store : ::Sebas::Platform::Store::Store,
                                           executor : ::Sebas::Tools::Executor,
                                           policy : ::Sebas::Sessions::Scheduling::PolicySnapshot,
                                           body : String) : Tuple(Hash(String, String), Array(String))
          map = Hash(String, String).new
          events = [] of String
          config.completed_history_batches.times do |idx|
            session_key = session_key_for(idx % config.active_sessions)
            eid = "#{config.run_id}:hist:#{idx}"
            batch_id = insert_batch(store, session_key, eid, "#{body}:hist:#{idx}", policy)
            advance_to_running(store, batch_id)
            store.record_intent(eid, "message", %({"event_id":#{eid.to_json}}))
            store.finish_intent(eid, "dispatched")
            send_via_tool(store, executor, session_key, eid, "evt:#{eid}|done")
            store.finish_intent(eid, "done")
            store.settle_batch(batch_id, ::Sebas::Sessions::Scheduling::BatchStatus::Running,
              ::Sebas::Sessions::Scheduling::BatchStatus::Done,
              [::Sebas::Platform::Store::Store::MemberMove.new(
                ::Sebas::Sessions::Scheduling::InputStatus::Dispatched,
                ::Sebas::Sessions::Scheduling::InputStatus::Done, nil)])
            settled_at = store.session_batch(batch_id).try(&.settled_at) || ""
            map[batch_id] = settled_at
            events << eid
          end
          {map, events}
        end

        private def seed_running_lost_cb(config : RecoveryConfig,
                                         store : ::Sebas::Platform::Store::Store,
                                         executor : ::Sebas::Tools::Executor,
                                         policy : ::Sebas::Sessions::Scheduling::PolicySnapshot,
                                         body : String) : Tuple(Array(String), Array(String))
          batches = [] of String
          events = [] of String
          config.running_completed_lost_cb_batches.times do |idx|
            session_key = session_key_for(idx % config.active_sessions)
            eid = "#{config.run_id}:lostcb:#{idx}"
            batch_id = insert_batch(store, session_key, eid, "#{body}:lostcb:#{idx}", policy)
            advance_to_running(store, batch_id)
            store.record_intent(eid, "message", %({"event_id":#{eid.to_json}}))
            store.finish_intent(eid, "dispatched")
            send_via_tool(store, executor, session_key, eid, "evt:#{eid}|lostcb")
            store.finish_intent(eid, "done")
            batches << batch_id
            events << eid
          end
          {batches, events}
        end

        private def seed_running_dispatched(config : RecoveryConfig,
                                            store : ::Sebas::Platform::Store::Store,
                                            executor : ::Sebas::Tools::Executor,
                                            policy : ::Sebas::Sessions::Scheduling::PolicySnapshot,
                                            body : String) : Tuple(Array(String), Array(String), Array(String), Array(String))
          done_batches = [] of String
          done_events = [] of String
          unk_batches = [] of String
          unk_events = [] of String
          config.running_started_dispatched_batches.times do |idx|
            session_key = session_key_for(idx % config.active_sessions)
            eid = "#{config.run_id}:disp:#{idx}"
            batch_id = insert_batch(store, session_key, eid, "#{body}:disp:#{idx}", policy)
            advance_to_running(store, batch_id)
            store.record_intent(eid, "message", %({"event_id":#{eid.to_json}}))
            store.finish_intent(eid, "dispatched")
            if idx.even?
              send_via_tool(store, executor, session_key, eid, "evt:#{eid}|disp-done")
              done_batches << batch_id
              done_events << eid
            else
              store.memo_put("tool-send:send:acc0:#{eid}", "intent")
              unk_batches << batch_id
              unk_events << eid
            end
          end
          {done_batches, done_events, unk_batches, unk_events}
        end

        private def seed_running_not_started(config : RecoveryConfig,
                                             store : ::Sebas::Platform::Store::Store,
                                             policy : ::Sebas::Sessions::Scheduling::PolicySnapshot,
                                             body : String) : Tuple(Array(String), Array(String))
          batches = [] of String
          events = [] of String
          config.running_not_started_batches.times do |idx|
            session_key = session_key_for(idx % config.active_sessions)
            eid = "#{config.run_id}:notstart:#{idx}"
            batch_id = insert_batch(store, session_key, eid, "#{body}:notstart:#{idx}", policy)
            advance_to_running(store, batch_id)
            batches << batch_id
            events << eid
          end
          {batches, events}
        end

        private def seed_unfinished_queued(config : RecoveryConfig,
                                           store : ::Sebas::Platform::Store::Store,
                                           policy : ::Sebas::Sessions::Scheduling::PolicySnapshot,
                                           body : String) : Tuple(Array(String), Array(String))
          batches = [] of String
          events = [] of String
          config.unfinished_queued_batches.times do |idx|
            session_key = session_key_for(idx % config.active_sessions)
            eid = "#{config.run_id}:queued:#{idx}"
            batch_id = insert_batch(store, session_key, eid, "#{body}:queued:#{idx}", policy)
            store.transition_session_batch(batch_id, ::Sebas::Sessions::Scheduling::BatchStatus::Collecting,
              ::Sebas::Sessions::Scheduling::BatchStatus::Sealed,
              ::Sebas::Sessions::Scheduling::SealReason::Flush.to_s)
            store.transition_session_batch(batch_id, ::Sebas::Sessions::Scheduling::BatchStatus::Sealed,
              ::Sebas::Sessions::Scheduling::BatchStatus::Queued)
            batches << batch_id
            events << eid
          end
          {batches, events}
        end

        private def seed_unfinished_collecting(config : RecoveryConfig,
                                               store : ::Sebas::Platform::Store::Store,
                                               policy : ::Sebas::Sessions::Scheduling::PolicySnapshot,
                                               body : String) : Tuple(Array(String), Array(String))
          batches = [] of String
          events = [] of String
          config.unfinished_collecting_batches.times do |idx|
            session_key = session_key_for(idx % config.active_sessions)
            eid = "#{config.run_id}:collect:#{idx}"
            batch_id = insert_batch(store, session_key, eid, "#{body}:collect:#{idx}", policy)
            batches << batch_id
            events << eid
          end
          {batches, events}
        end

        private def seed_unfinished_tasks(config : RecoveryConfig,
                                          store : ::Sebas::Platform::Store::Store) : Array(String)
          ids = [] of String
          config.unfinished_tasks.times do |idx|
            tid = "#{config.run_id}:task:#{idx}"
            store.create_task(tid, "bench_recovery", payload: %({"idx":#{idx}}))
            store.checkpoint(tid, 1)
            ids << tid
          end
          ids
        end

        private def insert_batch(store : ::Sebas::Platform::Store::Store,
                                 session_key : String, event_id : String, payload : String,
                                 policy : ::Sebas::Sessions::Scheduling::PolicySnapshot) : String
          seq = store.next_session_seq(session_key)
          batch_id = ::Sebas::Sessions::Scheduling.batch_id_for(session_key, seq)
          batch = ::Sebas::Sessions::Scheduling::Batch.new(
            batch_id: batch_id, session_key: session_key,
            status: ::Sebas::Sessions::Scheduling::BatchStatus::Collecting,
            policy_snapshot: policy, first_seq: seq, last_seq: seq,
            created_at: ::Time.utc.to_rfc3339, sealed_at: nil, seal_reason: nil
          )
          env = ::Sebas::Sessions::Scheduling::InputEnvelope.new(
            event_id: event_id, session_key: session_key, source: "bench",
            sender: "recovery-driver", received_seq: seq,
            received_at: "2026-12-03T00:00:00Z", source_occurred_at: nil,
            payload: payload, policy_snapshot: policy
          )
          store.admit_new_batch(batch, env, 0)
          batch_id
        end

        private def advance_to_running(store : ::Sebas::Platform::Store::Store, batch_id : String) : Nil
          store.transition_session_batch(batch_id, ::Sebas::Sessions::Scheduling::BatchStatus::Collecting,
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed,
            ::Sebas::Sessions::Scheduling::SealReason::Flush.to_s)
          store.transition_session_batch(batch_id, ::Sebas::Sessions::Scheduling::BatchStatus::Sealed,
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued)
          store.transition_batch_inputs(batch_id, ::Sebas::Sessions::Scheduling::InputStatus::Batched,
            ::Sebas::Sessions::Scheduling::InputStatus::Dispatched)
          store.transition_session_batch(batch_id, ::Sebas::Sessions::Scheduling::BatchStatus::Queued,
            ::Sebas::Sessions::Scheduling::BatchStatus::Running)
        end

        private def build_policy(mode : String) : ::Sebas::Sessions::Scheduling::PolicySnapshot
          ::Sebas::Sessions::Scheduling::PolicySnapshot.new(
            mode, 0_i64, 0_i64, 1_i64, 65_536_i64,
            false, "session", 1_i64, 10_000_i64, 16_777_216_i64,
            false, 300_i64, 16_i64, 30_000_i64
          )
        end

        private def anonymous_body(message_bytes : Int32) : String
          prefix = "rec-bench:"
          pad = Math.max(message_bytes - prefix.bytesize - 24, 0)
          prefix + ("x" * pad)
        end
      end
    end
  end
end
