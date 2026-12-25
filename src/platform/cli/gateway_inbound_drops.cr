# email 入站丢弃记录与下一轮一次性提示（M12.3-WP3 #1040；契约
# email-inbound-normalization.md §5.5）。
module Sebas
  module Platform
    module CLI
      module GatewayInboundDrops
        Log                       = Sebas::Log.for("gateway")
        REASON_NO_BINDING         = "no_binding"
        REASON_ADMISSION_REJECTED = "admission_rejected"

        # 仅 email 写入；其它渠道行为不变。写失败只告警，不阻断入站主链。
        def record_inbound_drop(event : Bus::InboundMessage, session_key : String?, reason : String) : Nil
          return unless event.channel_type == "email"
          @store.record_inbound_drop(
            event.event_id, session_key, event.channel_type, event.account_id, event.peer,
            reason, event.content.bytesize
          )
        rescue ex : ::Exception
          Log.warn { "inbound drop record failed (event=#{event.event_id}): #{ex.class}" }
        end

        def record_no_binding_drop(event : Bus::InboundMessage) : Nil
          record_inbound_drop(event, nil, REASON_NO_BINDING)
        end

        def record_admission_rejected_drop(event : Bus::InboundMessage, session_key : String) : Nil
          record_inbound_drop(event, session_key, REASON_ADMISSION_REJECTED)
        end

        # 下一轮系统提示的未通知 drops；生成后立即标记 notified_at，同一行只
        # 提示一次，且不写 transcript。
        def inbound_drops_prompt(session_key : String) : String
          rows = @store.unnotified_inbound_drops(session_key, 100)
          return "" if rows.empty?
          lines = rows.map do |row|
            "- event_id=#{prompt_field(row.event_id)} reason=#{prompt_field(row.reason)} " \
            "bytes=#{row.bytes} peer=#{prompt_field(row.peer)} created_at=#{prompt_field(row.created_at)}"
          end
          text = "Inbound messages dropped for this session (shown once; not in transcript):\n#{lines.join("\n")}"
          @store.mark_inbound_drops_notified(rows.map(&.id))
          text
        rescue ex : ::Exception
          Log.warn { "inbound drops prompt failed: #{ex.class}" }
          ""
        end

        private def prompt_field(value : String) : String
          clean = value.valid_encoding? ? value : value.scrub
          clean.gsub(/[\r\n]+/, " ").strip[0, 200]
        end
      end
    end
  end
end
