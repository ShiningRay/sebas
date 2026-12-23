require "json"
require "./gateway_dispatch"
require "../../sessions/scheduling/steer"
require "../../log"

module Sebas
  module Platform
    module CLI
      # 控制命令接线（M6.5-WP3 #266）：/stop 与 /flush。两者与 /steer 同族——
      # 由 gateway 在入口统一识别（TUI 端零解析，email 同一口径），命令本身
      # 不进批次（否则 /flush 会把自己 admit 进待 seal 的 collecting 桶）。
      # include mixin，实例变量由宿主 Gateway 提供（@store/@executor/
      # @steer_registry/@scheduling/@lifecycle_store）。
      module GatewayControl
        Log = Sebas::Log.for("gateway")

        STOP_COMMAND  = "/stop"
        FLUSH_COMMAND = "/flush"

        # 控制命令识别（M8.6-WP1 #653）：由 CommandRegistry 判定后限定 /stop、/flush。
        # 保留此谓词供兼容路径与既有 spec 使用；新入口统一走 dispatch_chat_command。
        private def control_command?(content : String) : Bool
          lookup = ::Sebas::Platform::CLI::CommandRegistry.parse(content)
          return false unless lookup.kind.matched?
          lookup.spec.try { |spec| %w[stop flush].includes?(spec.name) } || false
        end

        # 两个控制命令的统一入口（仅一个能命中，逐条判定）
        private def handle_control_commands(message : Bus::InboundMessage, session_key : String,
                                            record_intent : Bool = false) : Bool
          return true if handle_stop_command(message, session_key, record_intent)
          handle_flush_command(message, session_key, record_intent)
        end

        # 命令类消息（/stop、/flush、/steer）在入批前短路：命中任一即返回 true。
        # M8.6-WP1：#help 与未知命令同样由统一入口处理（批次兜底路径共用）。
        private def handle_command_message(message : Bus::InboundMessage, session_key : String) : Bool
          dispatch_chat_command(message, session_key)
        end

        # /stop（M6.5-WP3 #266）：只标记当前活跃 turn——协作式中断，在下一个
        # provider 调用前或工具启动边界生效，不取消运行中的工具、不篡改参数
        # （与 busy-interrupt-redirect 的「最小实现」偏差口径一致）。
        # 返回 true = 已按控制命令处理（调用方直接返回）。
        # matched=true 表示注册表已判定命中（email 引用剥离后正文可能不等于原文）；
        # 直接调用兼容路径时仍按原文整词校验。
        private def handle_stop_command(message : Bus::InboundMessage, session_key : String,
                                        record_intent : Bool = false,
                                        matched : Bool = false) : Bool
          return false unless matched || message.content.strip == STOP_COMMAND
          return true unless begin_control_intent(message, record_intent)
          return true if reject_control_on_archived(message, session_key, "stop")

          lease = @steer_registry.request_stop(session_key)
          # 回执只声明「已请求」，不声明「已停止」——生效要等下一个边界
          # （busy-interrupt-redirect §2.5：accepted ≠ 生效）
          receipt = lease ? "stop requested for turn #{lease.turn_id}" : "no active turn"
          reply_control_receipt(message, session_key, receipt)
          @store.finish_intent(message.event_id, "done") if record_intent
          Log.info { "stop command (event=#{message.event_id} session=#{session_key} status=#{lease.nil? ? "idle" : "marked"})" }
          true
        end

        # /flush（M6.5-WP3 #266）：只封存当前发送者（同来源渠道）所属的
        # collecting 桶——不提供 flush_all 的用户入口（一个发送者不该 seal
        # 他人还在聚合中的批次）。
        private def handle_flush_command(message : Bus::InboundMessage, session_key : String,
                                         record_intent : Bool = false,
                                         matched : Bool = false) : Bool
          return false unless matched || message.content.strip == FLUSH_COMMAND
          return true unless begin_control_intent(message, record_intent)
          return true if reject_control_on_archived(message, session_key, "flush")

          batch_id = @scheduling.flush_current_bucket(session_key, message.peer, message.channel_type)
          receipt = batch_id ? "sealed batch #{batch_id}" : "no collecting batch"
          reply_control_receipt(message, session_key, receipt)
          @store.finish_intent(message.event_id, "done") if record_intent
          Log.info { "flush command (event=#{message.event_id} session=#{session_key} batch=#{batch_id || "-"})" }
          true
        end

        # 幂等收口（与 handle_steer_command 同款）：重放时 done 直接跳过，
        # dispatched（落库后崩溃）继续幂等执行——两个命令都无副作用累积
        # （标记/封存均是幂等的状态迁移）。
        private def begin_control_intent(message : Bus::InboundMessage, record_intent : Bool) : Bool
          return true unless record_intent
          return true if @store.record_intent(message.event_id, "message", message.to_json)
          @store.intent_status(message.event_id) != "done"
        end

        # 归档会话可查不可写：控制命令同样拒绝并留审计
        private def reject_control_on_archived(message : Bus::InboundMessage,
                                               session_key : String, command : String) : Bool
          return false unless @lifecycle_store.archived?(session_key)
          Log.warn { "audit: #{command} rejected for archived session #{session_key} (event=#{message.event_id})" }
          # 归档会话拒绝时立即回执明确原因（不写 transcript，归档不可变）。
          reply_control_receipt(message, session_key, "#{command} rejected: session is archived")
          @store.finish_intent(message.event_id, "failed")
          true
        end

        # 回执走与正常回复相同的 message.send 通道（email 与 TUI 一致）；
        # 渠道不可达（如 tui 适配器尚未装配）只记日志，不影响命令已生效。
        # 归档会话只读（A4）：只发回执、不写 transcript（归档不可变）。
        private def reply_control_receipt(message : Bus::InboundMessage, session_key : String,
                                          receipt : String) : Nil
          if @lifecycle_store.archived?(session_key)
            Log.info { "read-only command receipt for archived session #{session_key} (event=#{message.event_id})" }
          else
            # 命令原文同外部消息一样带来源落库（它也经同一渠道发来）
            @store.append_transcript(session_key, "user", message.content.strip,
              source: Bus::MessageSource.of(message))
            @store.append_transcript(session_key, "agent", receipt)
          end
          send_args = JSON.parse({channel: message.channel_type, account: message.account_id, peer: message.peer, content: receipt}.to_json) # 回复显式带来源账号（M10.2-WP2 #876）：缺 account 会取同渠道首个 adapter 串号
          result = @executor.run("message.send", send_args,
            Tools::ToolContext.new(session_key, message.account_id, message.event_id, @store))
          Log.warn { "control receipt send failed (event=#{message.event_id}): #{result.error}" } unless result.ok?
        rescue ex
          Log.warn(exception: ex) { "control receipt reply failed (event=#{message.event_id})" }
        end
      end
    end
  end
end
