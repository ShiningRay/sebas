require "json"
require "../../orchestration/notices/delivery"
require "../../platform/bus/message_source"

# notice 内部投递链路（M12.6-WP2 #1066，契约 agent-broadcast-notices.md §5.3）：
# admit_notice 走现有 scheduling.admit（source=notice，不绕过调度/不改 binding 路由）；
# run_notice_batch 经 intent 三明治 + transcript 执行期写入 + agent_turn
# （collab_hops=0，单向无回投）；replay_unfinished 复用 process_notice_input 续跑。
# 方法由 Gateway include 后访问宿主 @config/@store/@scheduling/@lifecycle_store。
module Sebas
  module Platform
    module CLI
      module GatewayNotices
        Log                 = Sebas::Log.for("gateway")
        NOTICE_CHANNEL_TYPE = "notice"
        NOTICE_SENDER       = "system"

        # 目标存在性只认 @config.agents（不依赖 AgentRegistry）；先查归档会话
        # （skipped session_archived），再查未知目标（skipped unknown_agent）；
        # 其余经统一 scheduling.admit 入目标 notice 会话批次。accepted 时登记
        # kind=notice 会话元数据；duplicate 按幂等受理返回（不重复入队/touch）。
        def admit_notice(delivery : ::Sebas::Orchestration::Notices::Delivery) : ::Sebas::Orchestration::Notices::AdmissionOutcome
          # notice 会话键由 agent_id 确定性派生，不信任载荷里的 session_key
          # （防跨会话串投到主会话/collaboration 会话）。
          session_key = ::Sebas::Orchestration::Notices::Validation.session_key(delivery.agent_id)
          if @lifecycle_store.archived?(session_key)
            Log.warn do
              "audit: notice delivery skipped, session archived " \
              "(session=#{session_key} delivery=#{delivery.delivery_id})"
            end
            return ::Sebas::Orchestration::Notices::AdmissionOutcome.skipped("session_archived")
          end
          agent = @config.agents[delivery.agent_id]?
          unless agent
            Log.warn do
              "audit: notice delivery skipped, unknown target agent " \
              "(agent=#{delivery.agent_id} delivery=#{delivery.delivery_id})"
            end
            return ::Sebas::Orchestration::Notices::AdmissionOutcome.skipped("unknown_agent")
          end
          snapshot = Sessions::Scheduling::Policy.resolve_session(@config.gateway.session, agent.session)
          envelope = Sessions::Scheduling::InputEnvelope.new(
            delivery.delivery_id, session_key, NOTICE_CHANNEL_TYPE, NOTICE_SENDER, 0_i64,
            ::Time.utc.to_rfc3339, nil, delivery.payload, snapshot
          )
          receipt = scheduling.admit(envelope)
          case receipt.status
          when "accepted"
            begin
              @lifecycle_store.touch(session_key, delivery.agent_id, NOTICE_CHANNEL_TYPE)
            rescue ex
              Log.warn(exception: ex) do
                "notice lifecycle touch failed (delivery=#{delivery.delivery_id})"
              end
            end
            Log.info do
              "notice admitted (session=#{session_key} delivery=#{delivery.delivery_id} " \
              "batch=#{receipt.batch_id})"
            end
            ::Sebas::Orchestration::Notices::AdmissionOutcome.accepted(receipt.batch_id)
          when "duplicate"
            Log.info do
              "notice admission duplicate (session=#{session_key} delivery=#{delivery.delivery_id})"
            end
            ::Sebas::Orchestration::Notices::AdmissionOutcome.accepted
          else
            Log.warn do
              "audit: notice admission rejected (session=#{session_key} " \
              "delivery=#{delivery.delivery_id} status=#{receipt.status})"
            end
            ::Sebas::Orchestration::Notices::AdmissionOutcome.rejected
          end
        end

        # 收方 notice 会话批次执行（run_batch_job 按 channel_type=notice 分流）：
        # 逐成员还原 Delivery 并消费；单目标失败不阻断其他目标（逐 input 隔离）。
        private def run_notice_batch(session_key : String, batch_id : String) : Array(String)
          failed = [] of String
          @store.batch_inputs(batch_id).each do |input|
            begin
              delivery = ::Sebas::Orchestration::Notices::Delivery.from_payload(input.payload)
              process_notice_input(delivery, session_key)
            rescue ex : JSON::ParseException
              Log.error(exception: ex) { "notice payload unparsable (event=#{input.event_id})" }
            rescue ex : ::Exception
              Log.error(exception: ex) { "notice delivery failed (event=#{input.event_id})" }
              mark_notice_intent_failed(input.event_id)
            end
            failed << input.event_id if @store.intent_status(input.event_id) != "done"
          end
          failed
        end

        # notice 消费：intent 三明治 + transcript 执行期写入（按 [notice: id] 去重）+ task 复用 +
        # 单向 agent_turn（collab_hops=0，无 expect_reply/无回投）；成功 done，失败仅该目标 failed。
        private def process_notice_input(delivery : ::Sebas::Orchestration::Notices::Delivery,
                                         session_key : String, replay : Bool = false) : Nil
          return unless replay || @store.record_intent(delivery.delivery_id, "message", delivery.payload)
          @store.finish_intent(delivery.delivery_id, "dispatched")
          agent_name = session_key.split(":")[1]? || delivery.agent_id
          agent = @config.agents[agent_name]?
          return mark_notice_unroutable(delivery, agent_name) unless agent
          if @lifecycle_store.archived?(session_key)
            Log.warn do
              "audit: write rejected for archived session #{session_key} (delivery=#{delivery.delivery_id})"
            end
            @store.finish_intent(delivery.delivery_id, "failed")
            return
          end
          rows = @store.transcripts(session_key)
          task_id = "turn:#{delivery.delivery_id}"
          return if replay_notice_done?(rows, delivery, task_id)
          inject_notice_row(rows, delivery, session_key)
          return if notice_task_done?(task_id, delivery)
          run_notice_turn(agent_name, agent, session_key, delivery, task_id)
        end

        private def mark_notice_unroutable(delivery : ::Sebas::Orchestration::Notices::Delivery,
                                           agent_name : String) : Nil
          Log.error do
            "audit: notice session targets unknown agent #{agent_name} (delivery=#{delivery.delivery_id})"
          end
          @store.finish_intent(delivery.delivery_id, "failed")
        end

        # 崩溃于 agent 回复已落库、intent 未收口：直接收口，不重复 turn/回复。
        private def replay_notice_done?(rows : Array(::Sebas::Platform::Store::TranscriptRow),
                                        delivery : ::Sebas::Orchestration::Notices::Delivery,
                                        task_id : String) : Bool
          marker = "[notice: #{delivery.delivery_id}]"
          index = rows.index do |row|
            row.role == "user" && row.content.includes?(marker)
          end
          return false unless index
          done_reply = rows[(index + 1)..].find { |row| row.role == "agent" }
          return false unless done_reply
          if status = @store.task_status?(task_id)
            @store.complete_task(task_id, done_reply.content) unless status == "done"
          end
          @store.finish_intent(delivery.delivery_id, "done")
          true
        end

        private def inject_notice_row(rows : Array(::Sebas::Platform::Store::TranscriptRow),
                                      delivery : ::Sebas::Orchestration::Notices::Delivery,
                                      session_key : String) : Nil
          marker = "[notice: #{delivery.delivery_id}]"
          return if rows.any? { |row| row.role == "user" && row.content.includes?(marker) }
          @store.append_transcript(session_key, "user", delivery.content,
            source: ::Sebas::Platform::Bus::MessageSource.new(
              NOTICE_CHANNEL_TYPE, "internal", NOTICE_SENDER))
        end

        # 崩溃于 turn 完成之后、intent 收口之前：重放直接收口，不重复 turn/回复。
        private def notice_task_done?(task_id : String,
                                      delivery : ::Sebas::Orchestration::Notices::Delivery) : Bool
          return false unless @store.task_status?(task_id) == "done"
          @store.finish_intent(delivery.delivery_id, "done")
          true
        end

        private def run_notice_turn(agent_name : String, agent : Config::AgentConfig,
                                    session_key : String,
                                    delivery : ::Sebas::Orchestration::Notices::Delivery,
                                    task_id : String) : Nil
          unless @store.task_status?(task_id)
            @store.create_task(task_id, "turn", payload: delivery.payload)
          end
          reply = agent_turn(agent_name, agent, session_key, task_id: task_id,
            event_id: delivery.delivery_id, collab_hops: 0_i64)
          if notice_failed_reply?(reply)
            Log.warn do
              "notice turn failed (delivery=#{delivery.delivery_id})"
            end
            @store.fail_task(task_id, reply)
            @store.finish_intent(delivery.delivery_id, "failed")
            return
          end
          @store.append_transcript(session_key, "agent", reply)
          @store.complete_task(task_id, reply)
          @store.finish_intent(delivery.delivery_id, "done")
        rescue ex : ::Exception
          Log.error(exception: ex) { "notice turn failed (delivery=#{delivery.delivery_id})" }
          fail_notice_task(task_id, delivery.delivery_id, ex.message)
          @store.finish_intent(delivery.delivery_id, "failed")
        end

        private def notice_failed_reply?(reply : String) : Bool
          ::Sebas::Providers::ErrorText.provider_failure_reply?(reply) ||
            reply.starts_with?("(turn denied") ||
            reply.starts_with?(::Sebas::Context::TurnRuntime.failure_prefix)
        end

        private def fail_notice_task(task_id : String, delivery_id : String, message : String?) : Nil
          @store.fail_task(task_id, message) if @store.task_status?(task_id)
        rescue ex : ::Exception
          Log.warn(exception: ex) { "notice task fail mark skipped (delivery=#{delivery_id})" }
        end

        private def mark_notice_intent_failed(event_id : String) : Nil
          status = @store.intent_status(event_id)
          @store.finish_intent(event_id, "failed") if status && status != "done" && status != "failed"
        rescue ex : ::Exception
          Log.warn(exception: ex) { "notice intent fail mark skipped (event=#{event_id})" }
        end
      end
    end
  end
end
