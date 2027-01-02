require "json"
require "../../admin/service/messages"
require "../../platform/bus/message_source"

# CLI 用户消息链路（M12.5-WP4 #1058，契约 sebas-cli-agent-facing.md §4.2、
# spec 09「messages.send 协议与裁决」WP0 #1054 裁决 A）：
# - admit_cli_message：messages.send 的 admission 回调——归档/存在性校验后经
#   统一 Registry#inject_cli 进 admission（同一批次/字节预算/容量守卫与
#   admission.inject 审计），缺省键 accepted 时 touch 登记（失败不改结果）。
# - process_cli_message：消费侧专用分支——intent 三明治 + 追加 cli 来源用户
#   转录 + 在生效会话跑目标 agent turn，仅落会话转录，不调用外部渠道
#   message.send、不向渠道出站；replay_unfinished 复用本方法续跑。
# 方法由 Gateway include 后访问宿主 @config/@store/@scheduling/@lifecycle_store。
module Sebas
  module Platform
    module CLI
      module GatewayCliMessages
        Log              = Sebas::Log.for("gateway")
        CLI_CHANNEL_TYPE = "cli"
        CLI_SENDER       = "cli"

        alias AdmitOutcome = ::Sebas::Admin::Service::MessagesService::AdmitOutcome

        # messages.send admission 回调（MessagesService::AdmitCallback 语义）：
        # 归档 → Archived；显式会话不存在/不属于目标 agent → NoSession；
        # 其余经 inject_cli admit，scheduler rejected → Rejected。
        def admit_cli_message(session_key : String, agent_id : String, event_id : String,
                              payload_json : String, default_key : Bool) : AdmitOutcome
          unless @admission_open.get
            Log.warn { "audit: cli message rejected, gateway not ready (session=#{session_key} event=#{event_id})" }
            return AdmitOutcome::Rejected
          end
          if @lifecycle_store.archived?(session_key)
            Log.warn { "audit: cli message rejected, session archived (session=#{session_key} event=#{event_id})" }
            return AdmitOutcome::Archived
          end
          unless default_key
            row = @lifecycle_store.get(session_key)
            if row.nil? || row.agent_id != agent_id
              Log.warn { "audit: cli message rejected, explicit session missing or not owned (session=#{session_key} agent=#{agent_id} event=#{event_id})" }
              return AdmitOutcome::NoSession
            end
          end
          agent = @config.agents[agent_id]?
          unless agent
            Log.warn { "audit: cli message rejected, unknown agent (agent=#{agent_id} event=#{event_id})" }
            return AdmitOutcome::NoSession
          end
          snapshot = Sessions::Scheduling::Policy.resolve_session(@config.gateway.session, agent.session)
          receipt = scheduling.inject_cli(session_key, event_id, payload_json, snapshot)
          if receipt.status == "accepted"
            if default_key
              begin
                @lifecycle_store.touch(session_key, agent_id, "user")
              rescue ex
                # touch 失败不改 admission 结果（事件已受理；仅元数据缺失）
                Log.warn(exception: ex) { "cli lifecycle touch failed (event=#{event_id})" }
              end
            end
            Log.info { "cli message admitted (session=#{session_key} event=#{event_id} batch=#{receipt.batch_id})" }
            return AdmitOutcome::Accepted
          end
          Log.warn { "audit: cli admission rejected (session=#{session_key} event=#{event_id} status=#{receipt.status})" }
          AdmitOutcome::Rejected
        end

        # 批次内逐输入分流（run_batch_job 默认分支）：cli 来源走专用消费（仅落
        # 会话转录、不向渠道出站，含显式既有渠道会话），其余走 process_message。
        # 返回未完成 event_id（与 notice/collaboration 分支同形状）；payload
        # 解析失败向上抛由 run_batch_job 外层 rescue 统一 batch_crashed。
        private def run_dispatch_batch(batch_id : String, session_key : String) : Array(String)
          failed = [] of String
          @store.batch_inputs(batch_id).each do |input|
            message = Bus::InboundMessage.from_json(input.payload)
            if message.channel_type == CLI_CHANNEL_TYPE
              process_cli_message(message, admitted_session: session_key)
            else
              process_message(message, admitted_session: session_key)
            end
            failed << input.event_id if @store.intent_status(input.event_id) != "done"
          end
          failed
        end

        # cli 消息消费：intent 三明治（record_intent/finish_intent）+ cli 来源
        # 用户转录 + agent turn + 仅落会话转录（无渠道出站）；成功 done，失败
        # failed 且不自动重试。admitted_session 为 admission 时的会话键（缺省
        # 键派生自 event_id 的 agent 段，binding 热换不影响归属）。
        def process_cli_message(message : Bus::InboundMessage, replay : Bool = false,
                                admitted_session : String? = nil) : Nil
          session_key = admitted_session || default_cli_session_key(message.event_id) || ""
          intent_new = replay || @store.record_intent(message.event_id, "message", message.to_json)
          return unless intent_new
          @store.finish_intent(message.event_id, "dispatched")
          agent_name = session_key.split(":")[1]? || ""
          agent = resolve_cli_agent(agent_name, message.event_id)
          unless agent
            @store.finish_intent(message.event_id, "failed")
            return
          end
          if @lifecycle_store.archived?(session_key)
            Log.warn do
              "audit: write rejected for archived session #{session_key} (event=#{message.event_id})"
            end
            @store.finish_intent(message.event_id, "failed")
            return
          end
          run_cli_turn(agent_name, agent, session_key, message, replay)
        rescue ex : ::Exception
          Log.error(exception: ex) { "cli message processing failed (event=#{message.event_id})" }
          mark_cli_intent_failed(message.event_id)
          begin
            task_id = "turn:#{message.event_id}"
            @store.fail_task(task_id, ex.message) if @store.task_status?(task_id)
          rescue ex : ::Exception
            Log.warn(exception: ex) { "cli task fail mark skipped (event=#{message.event_id})" }
          end
        end

        # 崩溃恢复重放（replay_unfinished 分支）：会话归属回查 admission 时的
        # envelope 行；无行回落 event_id 内嵌 agent 段的缺省键。
        def replay_cli_intent(intent_id : String, payload : String, status : String) : Nil
          message = Bus::InboundMessage.from_json(payload)
          admitted = @store.session_input_session_key(intent_id)
          Log.info { "replaying cli intent #{intent_id} (#{status})" }
          process_cli_message(message, replay: true,
            admitted_session: admitted || default_cli_session_key(intent_id))
        rescue ex : ::Exception
          Log.error(exception: ex) { "cli intent replay failed (#{intent_id})" }
        end

        # intent_id/event_id = cli:<agent_id>:<hex>（spec 09）；解析失败回 nil。
        private def default_cli_session_key(event_id : String) : String?
          agent_id = event_id.split(":")[1]?
          return if agent_id.nil? || agent_id.empty?
          ::Sebas::Agents.session_key(agent_id, "internal", CLI_CHANNEL_TYPE, "local")
        end

        # 会话键 agent 段解析目标 agent（admission 已校验存在；消费侧失败窗口
        # 仅崩溃恢复），未知记审计由调用方收口 failed。
        private def resolve_cli_agent(agent_name : String, event_id : String) : Config::AgentConfig?
          agent = @config.agents[agent_name]?
          Log.error { "audit: cli session targets unknown agent #{agent_name} (event=#{event_id})" } unless agent
          agent
        end

        # turn 执行与终态收口：task done 短路防重放重复；重放且 task 行已存在
        # （先转录后建行的崩溃窗除外）不再重复追加用户行；stop/失败/成功三态
        # 与 process_message 同口径，但不调用外部渠道 message.send。
        private def run_cli_turn(agent_name : String, agent : Config::AgentConfig,
                                 session_key : String, message : Bus::InboundMessage,
                                 replay : Bool) : Nil
          task_id = "turn:#{message.event_id}"
          # 崩溃于 agent 回复已落库、intent 未收口：直接收口，不重复 turn/转录
          # （notice 同套口径）。
          if @store.task_status?(task_id) == "done"
            @store.finish_intent(message.event_id, "done")
            return
          end
          unless replay && @store.task_status?(task_id)
            @store.append_transcript(session_key, "user", message.content,
              source: Bus::MessageSource.of(message))
          end
          task = turn_task(message, replay) # 重放复用 turn 行（同 gateway_dispatch）
          reply = agent_turn(agent_name, agent, session_key, task_id: task.id, event_id: message.event_id)
          finalize_cli_turn(session_key, message.event_id, task, reply)
        end

        private def finalize_cli_turn(session_key : String, event_id : String,
                                      task : ::Sebas::Platform::Store::TaskRow, reply : String) : Nil
          if reply == ::Sebas::Agents::AgentRuntime::STOPPED_TEXT
            @store.append_transcript(session_key, "agent", reply)
            @store.stop_task(task.id, reply)
            @store.finish_intent(event_id, "done")
          elsif cli_failed_reply?(reply)
            Log.warn { "cli turn failed (event=#{event_id})" }
            @store.fail_task(task.id, reply)
            @store.finish_intent(event_id, "failed")
          else
            @store.append_transcript(session_key, "agent", reply)
            @store.complete_task(task.id, reply)
            @store.finish_intent(event_id, "done")
          end
        end

        private def cli_failed_reply?(reply : String) : Bool
          ::Sebas::Providers::ErrorText.provider_failure_reply?(reply) ||
            reply.starts_with?("(turn denied") ||
            reply.starts_with?(::Sebas::Context::TurnRuntime.failure_prefix)
        end

        private def mark_cli_intent_failed(event_id : String) : Nil
          status = @store.intent_status(event_id)
          @store.finish_intent(event_id, "failed") if status && status != "done" && status != "failed"
        rescue ex : ::Exception
          Log.warn(exception: ex) { "cli intent fail mark skipped (event=#{event_id})" }
        end
      end
    end
  end
end
