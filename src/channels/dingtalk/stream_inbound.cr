# 钉钉 Stream 帧处理与入站闸（M10.3-WP2 #888；M10.3-WP4 #890）。
#
# 由 StreamAdapter include：帧解码、SYSTEM ping/disconnect 处理、CALLBACK 归一
# 后先过前置入站闸，再落 inbox、回 ACK、发 Bus、置 dispatched。闸返回 false 的
# 消息（未配对账号、配对码、不可路由 peer）审计丢弃：仍回 ACK 但不写 inbox、
# 不进 Bus/Agent；重放（replay=true）同样过闸。消息内容/配对码不进日志。
module Sebas
  module Channels
    module Dingtalk
      module StreamInbound
        Log = ::Sebas::Log.for("channels.dingtalk.stream")

        private def handle_frame(raw : String, session : WsSession) : Bool
          parsed = JSON.parse(raw)
          frame = parsed.as_h?
          return true unless frame
          type = Dingtalk.string_value(frame["type"]?)
          headers = frame["headers"]?.try(&.as_h?) || {} of String => ::JSON::Any
          message_id = Dingtalk.string_value(headers["messageId"]?)
          topic = Dingtalk.string_value(headers["topic"]?)
          data = parse_frame_data(frame["data"]?)
          case type
          when "SYSTEM"
            handle_system(topic, data, message_id, session)
          when "CALLBACK"
            handle_callback(data, message_id, session) if topic == BOT_TOPIC
            true
          else
            true
          end
        rescue ::JSON::ParseException
          Log.warn { "dingtalk frame invalid (account=#{@account.id})" }
          true
        rescue ex : Exception
          Log.warn { "dingtalk frame handling failed (account=#{@account.id}): #{ex.class.name}" }
          true
        end

        # SYSTEM ping 回 opaque；disconnect 返回 false 让会话结束并由外层重新取
        # ticket 建连。其它 SYSTEM 帧忽略。
        private def handle_system(topic : String, data : ::JSON::Any?,
                                  message_id : String, session : WsSession) : Bool
          case topic
          when "ping"
            opaque = data.try(&.["opaque"]?)
            send_ack(session, Dingtalk.ping_ack(message_id, opaque))
            true
          when "disconnect"
            false
          else
            true
          end
        end

        # 前置入站闸（M10.3-WP4 #890）：落 inbox 之前调用。异常/未注入按放行
        # 旧行为；注入后异常 fail-closed 丢弃并审计（不记内容/码）。
        private def gate_allows?(normalized : NormalizedInbound, replay : Bool) : Bool
          gate = @inbound_gate
          return true unless gate
          gate.call(normalized, replay)
        rescue ex : Exception
          Log.warn { "dingtalk inbound gate failed fail-closed (account=#{@account.id} event=#{normalized.event_id}): #{ex.class.name}" }
          false
        end

        private def handle_callback(data : ::JSON::Any?, message_id : String,
                                    session : WsSession) : Nil
          return unless data
          normalized = Dingtalk.normalize_inbound(@account.id, data)
          return unless normalized

          unless gate_allows?(normalized, replay: false)
            # 未配对/配对码/不可路由：已由闸审计；按 messageId 回 ACK 但不落 inbox、
            # 不发 Bus、不触发 Agent。
            send_ack(session, Dingtalk.callback_ack(message_id)) unless message_id.empty?
            return
          end

          entry = ::Sebas::Platform::Store::DingtalkIncoming.new(
            account_id: @account.id,
            event_id: normalized.event_id,
            msg_id: normalized.msg_id,
            peer: normalized.peer,
            chat_type: normalized.chat_type,
            conversation_id: normalized.conversation_id,
            conversation_type: normalized.conversation_type,
            sender_staff_id: normalized.sender_staff_id,
            sender_corp_id: normalized.sender_corp_id,
            sender_nick: normalized.sender_nick,
            robot_code: normalized.robot_code,
            content: normalized.content,
            raw: normalized.raw,
            session_webhook: normalized.session_webhook,
            session_webhook_expired_time: normalized.session_webhook_expired_time,
          )
          inserted = @dingtalk_store.incoming_save(entry, @vault)
          # 只有落库事务提交（或确认已有同一行）之后才允许 ACK。
          send_ack(session, Dingtalk.callback_ack(message_id)) unless message_id.empty?
          publish_normalized(normalized) if inserted
        end

        private def parse_frame_data(node : ::JSON::Any?) : ::JSON::Any?
          return unless node
          if text = node.as_s?
            parsed = JSON.parse(text)
            return parsed.as_h? ? parsed : nil
          end
          node.as_h? ? node : nil
        rescue ::JSON::ParseException
          nil
        end

        private def send_ack(session : WsSession, frame : String) : Nil
          session.send(frame)
        rescue ex : Exception
          # ACK 失败不丢已放行消息：连接由外层重连/补投。
          Log.warn { "dingtalk ack send failed (account=#{@account.id}): #{ex.class.name}" }
        end

        private def publish_normalized(normalized : NormalizedInbound) : Nil
          inbound = ::Sebas::Platform::Bus::InboundMessage.new(
            event_id: normalized.event_id,
            channel_type: CHANNEL_TYPE,
            account_id: @account.id,
            peer: normalized.peer,
            content: normalized.content,
            message_id: normalized.msg_id,
            source: ::Sebas::Platform::Bus::SourceContext.new(
              chat_type: normalized.chat_type,
              sender: normalized.sender_staff_id,
            ),
          )
          @bus.publish(inbound)
          @dingtalk_store.incoming_mark_dispatched(normalized.event_id)
        end

        # F1：循环分页直到空；一次启动/重连必须补投完全部未投递行。重放同样
        # 过闸（replay=true）：未配对/码形/不可路由行不重放，标记已处理。
        private def replay_all_pending(generation : RunGeneration) : Nil
          loop do
            break unless generation.running?
            rows = @dingtalk_store.incoming_unpublished(@account.id, 100)
            break if rows.empty?
            break unless replay_rows(generation, rows)
          end
        end

        private def replay_rows(generation : RunGeneration,
                                rows : Array(::Sebas::Platform::Store::DingtalkInboxRow)) : Bool
          rows.each do |row|
            return false unless generation.running?
            begin
              parsed = JSON.parse(row.raw)
              normalized = Dingtalk.normalize_inbound(@account.id, parsed) || return false
              unless gate_allows?(normalized, replay: true)
                @dingtalk_store.incoming_mark_dispatched(row.event_id)
                next
              end
              publish_normalized(normalized)
            rescue ex : Exception
              Log.warn { "dingtalk replay failed (account=#{@account.id}, event=#{row.event_id}): #{ex.class.name}" }
              return false
            end
          end
          true
        end
      end
    end
  end
end
