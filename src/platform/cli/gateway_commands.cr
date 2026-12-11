# 对话层命令统一入口（M8.6-WP1 #653，Proposal chat-slash-commands A1/A3/A5）。
#
# 入口约束：命令识别只在此处分发——`schedule_input`（TUI 分支内、admission 前）
# 与批次派发兜底路径都调 `dispatch_chat_command`；handler 专用判定（/steer
# 前缀、/stop 整词）仅在注册表命中后使用，不再作为第一判定。
require "./command_registry"
require "./gateway_control"
require "./gateway_steer"

module Sebas
  module Platform
    module CLI
      # 命令分发与回执（include mixin，实例变量由宿主 Gateway 提供）。
      module GatewayCommands
        Log = Sebas::Log.for("gateway.commands")

        # 统一命令入口：返回 true = 已按命令处理（调用方直接返回，不进批次）。
        private def dispatch_chat_command(message : Bus::InboundMessage, session_key : String,
                                          record_intent : Bool = false) : Bool
          lookup = CommandRegistry.parse(message.content)
          case lookup.kind
          when CommandRegistry::Kind::NotACommand
            false
          when CommandRegistry::Kind::Unknown
            # A3：符合文法但未注册——显式回执，不进批次、不送 LLM、不写 transcript。
            reply_unknown_command(message, session_key, lookup.name, record_intent)
            true
          else
            spec = lookup.spec
            return true unless spec
            case spec.name
            when "help"  then handle_help_command(message, session_key, record_intent)
            when "stop"  then handle_stop_command(message, session_key, record_intent)
            when "flush" then handle_flush_command(message, session_key, record_intent)
            when "steer" then handle_steer_command(message, session_key, record_intent, lookup.args)
            else              false
            end
          end
        end

        # /help：由注册表渲染（与 commands.list 同源，A6）。
        private def handle_help_command(message : Bus::InboundMessage, session_key : String,
                                        record_intent : Bool = false) : Bool
          return true unless begin_control_intent(message, record_intent)
          receipt = CommandRegistry.help_text(message.channel_type)
          reply_control_receipt(message, session_key, receipt)
          @store.finish_intent(message.event_id, "done") if record_intent
          Log.info { "help command (event=#{message.event_id} session=#{session_key})" }
          true
        end

        # A3 未知命令回执：单行、纯文本；不写 transcript。记录 intent 仅为
        # 重投去重与审计（重复投递只收口，不重复回执）。
        private def reply_unknown_command(message : Bus::InboundMessage, session_key : String,
                                          name : String, record_intent : Bool) : Nil
          return unless begin_control_intent(message, record_intent)
          receipt = "unknown command: /#{name}（可用 /help 查看）"
          send_receipt(message, session_key, receipt)
          @store.finish_intent(message.event_id, "done") if record_intent
          Log.info { "audit: unknown command /#{name} (event=#{message.event_id} session=#{session_key})" }
        end

        # 只发回执、不写 transcript 的发送路径（未知命令专用）。
        private def send_receipt(message : Bus::InboundMessage, session_key : String,
                                 receipt : String) : Nil
          send_args = JSON.parse({channel: message.channel_type, peer: message.peer, content: receipt}.to_json)
          result = @executor.run("message.send", send_args,
            Tools::ToolContext.new(session_key, message.account_id, message.event_id, @store))
          Log.warn { "command receipt send failed (event=#{message.event_id}): #{result.error}" } unless result.ok?
        rescue ex
          Log.warn(exception: ex) { "command receipt send failed (event=#{message.event_id})" }
        end
      end
    end
  end
end
